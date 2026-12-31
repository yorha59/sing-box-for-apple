import Foundation

@main
struct TailnetTest {
    static func main() throws {
        let original = """
        {
          // Existing profile and rules must survive.
          "outbounds":[{"type":"direct","tag":"original"}],
          "route":{"final":"original","rules":[{"network":"udp","action":"reject"}]},
          "endpoints":[{"type":"tailscale","tag":"existing"}]
        }
        """
        let disabled = try MCPTailnet.applying(to: original, port: 0)
        precondition(disabled == original)
        let result = try MCPTailnet.applying(to: original, port: 18101)
        typealias Object = [String: Any]
        let config = try JSONSerialization.jsonObject(with: Data(result.utf8)) as! Object
        let endpoints = config["endpoints"] as! [Object]
        precondition(endpoints.count == 2 && endpoints[0]["tag"] as? String == "existing")
        precondition(endpoints[0]["route_local_connections"] == nil)
        precondition(endpoints[0]["preserve_screen_sharing_ports"] == nil)
        precondition(endpoints[1]["route_local_connections"] as? Bool == true)
        precondition(endpoints[1]["preserve_screen_sharing_ports"] == nil)
        let route = config["route"] as! Object
        precondition(route["final"] as? String == "original")
        let rules = route["rules"] as! [Object]
        precondition(rules.count == 3 && rules[2]["network"] as? String == "udp")
        precondition(rules[0]["inbound"] as? String == MCPTailnet.tag)
        precondition(rules[0]["port"] as? Int == 18101 && rules[0]["network"] as? String == "tcp")
        precondition(rules[0]["ip_cidr"] as? [String] == ["127.0.0.1/32", "::1/128"])
        precondition(rules[1]["inbound"] as? String == MCPTailnet.tag && rules[1]["action"] as? String == "reject")
        for invalid in [result, #"{"route":{"rules":42}}"#, #"{"inbounds":[{"tag":"ios-mcp-tailnet"}]}"#] {
            precondition((try? MCPTailnet.applying(to: invalid, port: 18101)) == nil)
        }
        let peer = "100.64.1.2"
        let enabled = try MCPTailnet.applying(to: original, port: 18101, wdaPeer: peer)
        let updated = try JSONSerialization.jsonObject(with: Data(enabled.utf8)) as! Object
        let routed = (updated["route"] as! Object)["rules"] as! [Object]
        precondition(routed.count == 4 && routed[0]["port"] as? Int == 18101)
        let wda = routed[1]
        precondition(wda["inbound"] as? String == MCPTailnet.tag && wda["port"] as? Int == 8100)
        precondition(wda["source_ip_cidr"] as? [String] == [peer + "/32"])
        precondition(wda["ip_cidr"] as? [String] == ["127.0.0.1/32"] && wda["network"] as? String == "tcp")
        precondition(wda["outbound"] as? String == "ios-mcp-loopback" && wda["action"] as? String == "route")
        precondition(routed[2]["action"] as? String == "reject" && routed[3]["network"] as? String == "udp")
        for invalid in ["", "100.64.1.2/0", "100.64.1.256", "100.63.1.2", "100.128.0.1", "192.168.1.1", "100.64..1.2"] {
            precondition((try? MCPTailnet.applying(to: original, port: 18101, wdaPeer: invalid)) == nil)
        }
        precondition((try? MCPTailnet.applying(to: original, port: 8100, wdaPeer: peer)) == nil)
        print(result)
    }
}
