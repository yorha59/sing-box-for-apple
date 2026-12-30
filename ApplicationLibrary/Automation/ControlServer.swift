#if os(iOS)
  import Foundation
  import Network
  import Library
  import Combine
  import UIKit

  /// Foreground control: legacy loopback USB or explicitly enabled authenticated LAN TLS.
  @MainActor
  public final class ControlServer: ObservableObject {
    public static let shared = ControlServer()
    private var listener: NWListener?
    private var peers: [UUID: ControlPeer] = [:]
    private var router: ControlRouter?
    private var token = ""
    private var busy = false
    private var capturePeer: UUID?
    private var captureTask: Task<Any, Error>?
    private var backgroundID: UIBackgroundTaskIdentifier = .invalid
    private var inBackground = false
    private weak var environments: ExtensionEnvironments?
    private var monitor: NWPathMonitor?
    @Published private(set) var isEnabled = false
    var lanEnabled: Bool { isEnabled && configuration?.transport == "lan" }
    @Published private(set) var status = "Closed"
    @Published private(set) var addresses: [ControlLAN.Address] = []
    @Published private(set) var errorMessage: String?
    private var configuration: Configuration?
    var port: UInt16 { configuration?.port ?? 18101 }

    private static var configurationURL: URL {
      FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("automation.json")
    }

    func setLANEnabled(_ enabled: Bool) {
      do {
        var config =
          try configuration
          ?? Configuration(
            enabled: false, token: ControlLAN.newToken(), port: 18101, transport: "lan")
        config.enabled = enabled
        config.transport = "lan"
        try save(config)
        stop()
        if enabled, let environments { start(environments: environments) }
      } catch { errorMessage = error.localizedDescription }
    }

    func rotatePairingKey() {
      do {
        guard var config = configuration else { return }
        config.token = try ControlLAN.newToken()
        try save(config)
        stop()
        if let environments { start(environments: environments) }
      } catch { errorMessage = error.localizedDescription }
    }

    func pairingConfiguration(host: String) -> String {
      guard let configuration, lanEnabled else { return "" }
      let value: [String: Any] = [
        "transport": "lan", "host": host, "port": port, "token": configuration.token,
      ]
      guard
        let data = try? JSONSerialization.data(
          withJSONObject: value, options: [.sortedKeys, .prettyPrinted])
      else { return "" }
      return String(decoding: data, as: UTF8.self)
    }

    private func save(_ config: Configuration) throws {
      let file = Self.configurationURL
      try FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try JSONEncoder().encode(config).write(to: file, options: [.atomic, .completeFileProtection])
      configuration = config
      isEnabled = config.enabled
      errorMessage = nil
    }

    private struct Configuration: Codable {
      var enabled: Bool
      var token: String
      var port: UInt16
      var transport: String?
    }

    public func start(environments: ExtensionEnvironments) {
      inBackground = false
      self.environments = environments
      guard listener == nil else {
        if status == "Finishing capture" { status = lanEnabled ? "Listening · TLS" : "USB only" }
        return
      }
      guard let data = try? Data(contentsOf: Self.configurationURL),
        var config = try? JSONDecoder().decode(Configuration.self, from: data),
        config.token.utf8.count >= 32, config.port >= 1024
      else { return }
      // Upgrading a USB-only install never silently opens a LAN listener.
      if config.transport == nil {
        config.enabled = false
        config.transport = "lan"
        do { try save(config) } catch {
          errorMessage = error.localizedDescription
          return
        }
      }
      configuration = config
      isEnabled = config.enabled
      guard config.enabled else {
        status = "Closed"
        return
      }
      errorMessage = nil
      do {
        token = config.token
        if router == nil { router = ControlRouter(environments: environments) }
        let parameters: NWParameters
        if lanEnabled {
          parameters = ControlLAN.parameters(token: config.token)
        } else {
          parameters = .tcp
          parameters.requiredLocalEndpoint = .hostPort(
            host: "127.0.0.1", port: NWEndpoint.Port(rawValue: config.port)!)
        }
        let listener = try NWListener(
          using: parameters, on: NWEndpoint.Port(rawValue: config.port)!)
        status = "Starting"
        self.listener = listener
        listener.stateUpdateHandler = { [weak self] state in
          Task { @MainActor in
            guard let self, self.listener === listener else { return }
            switch state {
            case .ready: self.status = self.lanEnabled ? "Listening · TLS" : "USB only"
            case .waiting(let error):
              self.status = "Waiting"
              self.errorMessage = error.localizedDescription
            case .failed(let error):
              self.stop()
              self.errorMessage = error.localizedDescription
              self.status = "Failed"
            default: break
            }
          }
        }
        listener.newConnectionHandler = { [weak self] connection in
          Task { @MainActor in
            guard let self, self.listener === listener, !self.inBackground, self.peers.count < 8 else {
              connection.cancel()
              return
            }
            let id = UUID()
            let peer = ControlPeer(connection: connection) { [weak self] data in
              guard let self else { return Data() }
              return await self.process(data, peer: id)
            } onClose: { [weak self] in
              self?.peers.removeValue(forKey: id)
              self?.finishCapture(id)
            }
            self.peers[id] = peer
            peer.start()
          }
        }
        listener.start(queue: .main)
        if lanEnabled {
          let monitor = NWPathMonitor()
          self.monitor = monitor
          monitor.pathUpdateHandler = { [weak self] path in
            let names = Set(
              path.availableInterfaces.filter { $0.type == .wifi || $0.type == .wiredEthernet }.map(
                \.name))
            Task { @MainActor in
              guard let self, self.listener === listener else { return }
              self.addresses = ControlLAN.addresses(interfaces: names)
            }
          }
          monitor.start(queue: .main)
        }
      } catch {
        // Never log credentials, request arguments, or subscription contents.
        stop()
        errorMessage = error.localizedDescription
        status = "Failed"
      }
    }

    // Only finish a request authenticated before the scene left the foreground.
    // No new commands, including diagnostics, may start while backgrounded.
    public func enterBackground() {
      inBackground = true
      guard let id = capturePeer, backgroundID != .invalid else { stop(); return }
      status = "Finishing capture"
      for (other, peer) in Array(peers) where other != id { peer.close() }
      router?.suspend()
    }

    private func finishCapture(_ id: UUID) {
      guard capturePeer == id else { return }
      capturePeer = nil
      captureTask?.cancel()
      captureTask = nil
      let task = backgroundID
      backgroundID = .invalid
      if inBackground, listener != nil { stop() }
      if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
    }

    private func capture(_ id: UUID, router: ControlRouter, params: [String: Any]) async throws -> Any {
      guard capturePeer == nil else { throw ControlError("busy", "Capture response in progress") }
      capturePeer = id
      backgroundID = UIApplication.shared.beginBackgroundTask(withName: "MCP connection capture") { [weak self] in
        self?.finishCapture(id)
      }
      let task = Task { try await router.call("diagnostics_capture", params) }
      captureTask = task
      defer {
        // Give the client time to receive its final TLS response, even if it never closes.
        Task { [weak self] in
          try? await Task.sleep(nanoseconds: 3 * NSEC_PER_SEC)
          self?.finishCapture(id)
        }
      }
      return try await task.value
    }

    public func stop() {
      listener?.stateUpdateHandler = nil
      listener?.newConnectionHandler = nil
      listener?.cancel()
      listener = nil
      if let id = capturePeer { finishCapture(id) }
      monitor?.cancel()
      monitor = nil
      addresses = []
      status = lanEnabled ? "Paused · app in background" : "Closed"
      let active = Array(peers.values)
      peers.removeAll()
      active.forEach { $0.close() }
      router?.suspend()
      token = ""
    }

    private func process(_ data: Data, peer: UUID) async -> Data {
      var id: Any = NSNull()
      do {
        guard let request = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          request["jsonrpc"] as? String == "2.0", let requestID = request["id"],
          requestID is String || requestID is NSNumber
        else { throw ControlError("invalid_request", "Expected a JSON-RPC request with an id") }
        id = requestID
        guard let supplied = request["token"] as? String, secureEqual(supplied, token),
          !token.isEmpty
        else {
          throw ControlError("unauthorized", "Invalid control token")
        }
        guard !inBackground, !busy else {
          throw ControlError("busy", "Another command is in progress; no action was taken")
        }
        guard let method = request["method"] as? String, let router else {
          throw ControlError("invalid_request", "Missing method")
        }
        guard request["params"] == nil || request["params"] is [String: Any] else {
          throw ControlError("invalid_params", "params must be an object")
        }
        let params = request["params"] as? [String: Any] ?? [:]
        busy = true
        defer { busy = false }
        let result: Any
        if method == "diagnostics_capture" {
          result = try await capture(peer, router: router, params: params)
        } else {
          result = try await router.call(method, params)
        }
        return try JSONSerialization.data(
          withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result],
          options: [.sortedKeys, .fragmentsAllowed])
      } catch {
        let issue =
          error as? ControlError ?? ControlError("operation_failed", error.localizedDescription)
        return
          (try? JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": id,
            "error": ["code": -32000, "message": issue.message, "data": ["kind": issue.kind]],
          ])) ?? Data()
      }
    }

    private func secureEqual(_ lhs: String, _ rhs: String) -> Bool {
      let a = Array(lhs.utf8)
      let b = Array(rhs.utf8)
      guard a.count == b.count else { return false }
      return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
  }

#endif
