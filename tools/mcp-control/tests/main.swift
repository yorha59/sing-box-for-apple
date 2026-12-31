// macOS integration harness using the production TLS configuration and connection lifecycle.
import Foundation
import Network

@MainActor
func run() throws {
    let token = ProcessInfo.processInfo.environment["MCP_TEST_TOKEN"]!
    let listener = try NWListener(using: ControlLAN.parameters(token: token), on: .any)
    var peers: [UUID: ControlPeer] = [:]
    listener.stateUpdateHandler = { state in
        if case .ready = state { print(listener.port!.rawValue); fflush(stdout) }
    }
    listener.newConnectionHandler = { connection in
        Task { @MainActor in
            let id = UUID()
            let peer = ControlPeer(connection: connection, handler: { data in
                guard let request = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      request["token"] as? String == token, let requestID = request["id"] else { return Data() }
                var result: [String: Any] = ["authenticated": true, "control": ["transport": "lan-tls-psk"]]
                if request["method"] as? String == "large_response" { result["payload"] = String(repeating: "x", count: 2_000_000) }
                return try! JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": requestID, "result": result])
            }, onClose: { peers.removeValue(forKey: id) })
            peers[id] = peer
            peer.start()
        }
    }
    listener.start(queue: .main)
    // Retain listener while dispatchMain serves connections.
    _ = Unmanaged.passRetained(listener)
}
Task { @MainActor in try run() }
dispatchMain()
