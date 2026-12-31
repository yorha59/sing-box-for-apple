import Foundation

// Build an isolated local test profile for devices with Build 18 or later.
// Pass configuration on stdin only. The generated profile contains credentials.
@main
struct WDAProfile {
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 3, let port = Int(args[1]), port != 0 else {
            throw NSError(domain: "WDAProfile", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Usage: wda-profile MCP_PORT MAC_TAILSCALE_IPV4 < profile.json",
            ])
        }
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard let content = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        let config = try MCPTailnet.applying(to: content, port: port, wdaPeer: args[2])
        FileHandle.standardOutput.write(Data(config.utf8))
    }
}
