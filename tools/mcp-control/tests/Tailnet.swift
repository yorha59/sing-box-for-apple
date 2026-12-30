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
        print(result)
    }
}
