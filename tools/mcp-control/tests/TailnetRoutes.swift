import Foundation

@main
struct TailnetRoutesTest {
    typealias Object = [String: Any]
    static let tag = MCPTailnet.tag
    static let networks = ["192.168.28.0/24", "172.20.0.0/16"]

    static func check(subnets: [String], peers: Bool, hasTunnel: Bool = true) throws -> String {
        let inbounds: [Object] = hasTunnel ? [
            ["type": "tun", "tag": "device", "address": ["172.19.0.1/30"]],
            ["type": "mixed", "tag": "other", "listen": "127.0.0.1", "listen_port": 1080],
        ] : []
        let base: Object = [
            "inbounds": inbounds,
            "outbounds": [["type": "direct", "tag": "original"]],
            "route": ["rules": [["action": "sniff"], ["ip_is_private": true, "outbound": "original"]]],
        ]
        let input = String(decoding: try JSONSerialization.data(withJSONObject: base), as: UTF8.self)
        let plan = MCPTailnet.Plan(port: 18207, mcp: false, wdaPeers: [],
                                   subnetRoutes: subnets, routePeers: peers)
        let result = try MCPTailnet.applying(to: input, plan: plan)
        let config = try JSONSerialization.jsonObject(with: Data(result.utf8)) as! Object
        let endpoint = (config["endpoints"] as! [Object])[0]
        precondition((endpoint["accept_routes"] as? Bool ?? false) == (hasTunnel && !subnets.isEmpty))
        precondition(endpoint["route_local_connections"] as? Bool == true)
        precondition((endpoint["preserve_screen_sharing_ports"] as? Bool ?? false) == (hasTunnel && (peers || !subnets.isEmpty)))
        let rules = (config["route"] as! Object)["rules"] as! [Object]
        precondition(rules[0] as? [String: String] == ["inbound": tag, "action": "reject"])
        precondition(rules[rules.count - 2]["action"] as? String == "sniff")
        precondition(rules.last?["outbound"] as? String == "original")
        let routes = rules.dropFirst().dropLast(2)
        precondition(routes.count == (hasTunnel ? subnets.count + (peers ? 1 : 0) : 0))
        for (index, rule) in routes.enumerated() {
            precondition(rule["type"] as? String == "logical" && rule["mode"] as? String == "and")
            precondition(rule["action"] as? String == "route" && rule["outbound"] as? String == tag)
            let conditions = rule["rules"] as! [Object]
            precondition(conditions[0]["inbound"] as? [String] == ["device"])
            precondition(conditions[0]["network"] as? [String] == ["tcp", "udp"])
            precondition(conditions[0]["preferred_by"] as? [String] == [tag])
            precondition(conditions[1]["port"] as? Int == 53 && conditions[1]["invert"] as? Bool == true)
            let destinations = conditions[0]["ip_cidr"] as! [String]
            if index < subnets.count {
                precondition(destinations == [subnets[index]])
                precondition(conditions[2]["default_interface_address"] as? [String] == destinations)
                precondition(conditions[2]["invert"] as? Bool == true)
            } else {
                precondition(conditions.count == 2 && destinations == ["100.64.0.0/10", "fd7a:115c:a1e0::/48"])
            }
        }
        return result
    }

    static func main() throws {
        _ = try check(subnets: [], peers: false)
        _ = try check(subnets: [], peers: true)
        _ = try check(subnets: networks, peers: false)
        _ = try check(subnets: networks, peers: true, hasTunnel: false)
        print(try check(subnets: networks, peers: true))
    }
}
