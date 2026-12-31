import CryptoKit
import Foundation
import Network
import Security

/// TLS-PSK authenticates both peers using the out-of-band pairing secret.
/// There is no certificate trust override and no cleartext LAN fallback.
enum ControlLAN {
  static let identity = "sing-box-mcp-v1"

  static func parameters(token: String) -> NWParameters {
    let tls = NWProtocolTLS.Options()
    let key = Data(SHA256.hash(data: Data((identity + ":" + token).utf8)))
    let psk = key.withUnsafeBytes { DispatchData(bytes: $0) }
    let label = Data(identity.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
    sec_protocol_options_add_pre_shared_key(
      tls.securityProtocolOptions, psk as __DispatchData, label as __DispatchData)
    sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
    sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
    // ECDHE gives forward secrecy; ChaCha20-Poly1305 supplies authenticated encryption.
    sec_protocol_options_append_tls_ciphersuite(
      tls.securityProtocolOptions,
      tls_ciphersuite_t(rawValue: UInt16(TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256))!)
    let parameters = NWParameters(tls: tls, tcp: .init())
    parameters.prohibitedInterfaceTypes = [.cellular]
    parameters.acceptLocalOnly = true
    return parameters
  }

  static func newToken() throws -> String {
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
      throw NSError(
        domain: "MCP", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot generate pairing key"]
      )
    }
    return bytes.map { String(format: "%02x", $0) }.joined()
  }

  struct Address: Identifiable, Equatable {
    let interface: String
    let host: String
    var id: String { interface + ":" + host }
    func endpoint(port: UInt16) -> String {
      "tls://\(host.contains(":") ? "[\(host)]" : host):\(port)"
    }
  }

  static func addresses(interfaces: Set<String>) -> [Address] {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0, let first else { return [] }
    defer { freeifaddrs(first) }
    var result: [Address] = []
    var cursor: UnsafeMutablePointer<ifaddrs>? = first
    while let item = cursor {
      defer { cursor = item.pointee.ifa_next }
      let name = String(cString: item.pointee.ifa_name)
      guard interfaces.contains(name), let address = item.pointee.ifa_addr,
        item.pointee.ifa_flags & UInt32(IFF_UP) != 0,
        item.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
        [UInt8(AF_INET), UInt8(AF_INET6)].contains(address.pointee.sa_family)
      else { continue }
      var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      guard
        getnameinfo(
          address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0,
          NI_NUMERICHOST) == 0
      else { continue }
      let host = String(cString: buffer)
      // Link-local IPv6 zone identifiers are different on the peer; do not export them.
      guard !host.contains("%"), host != "0.0.0.0", host != "::" else { continue }
      result.append(Address(interface: name, host: host))
    }
    return result.sorted { $0.id < $1.id }
  }
}
