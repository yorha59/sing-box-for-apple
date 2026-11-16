#if os(iOS)
  import Foundation
  import Network
  import Library

  /// Opt-in, foreground-only command transport. Bound to loopback: use paired USB
  /// forwarding (or an authenticated SSH tunnel on the host), never an open LAN port.
  @MainActor
  public final class ControlServer {
    public static let shared = ControlServer()
    private var listener: NWListener?
    private var peers: [UUID: ControlPeer] = [:]
    private var router: ControlRouter?
    private var token = ""
    private var busy = false

    private struct Configuration: Decodable {
      let enabled: Bool
      let token: String
      let port: UInt16
    }

    public func start(environments: ExtensionEnvironments) {
      guard listener == nil else { return }
      let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("automation.json")
      guard let data = try? Data(contentsOf: file),
        let config = try? JSONDecoder().decode(Configuration.self, from: data),
        config.enabled, config.token.utf8.count >= 32, config.port >= 1024
      else { return }
      do {
        token = config.token
        if router == nil { router = ControlRouter(environments: environments) }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(
          host: "127.0.0.1", port: NWEndpoint.Port(rawValue: config.port)!)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.stateUpdateHandler = { [weak self] state in
          Task { @MainActor in
            if case .failed = state { self?.stop() }
          }
        }
        listener.newConnectionHandler = { [weak self] connection in
          Task { @MainActor in
            guard let self, self.listener != nil, self.peers.count < 8 else {
              connection.cancel()
              return
            }
            let id = UUID()
            let peer = ControlPeer(connection: connection) { [weak self] data in
              guard let self else { return Data() }
              return await self.process(data)
            } onClose: { [weak self] in
              self?.peers.removeValue(forKey: id)
            }
            self.peers[id] = peer
            peer.start()
          }
        }
        listener.start(queue: .main)
      } catch {
        // Never log credentials, request arguments, or subscription contents.
        stop()
      }
    }

    public func stop() {
      listener?.cancel()
      listener = nil
      let active = Array(peers.values)
      peers.removeAll()
      active.forEach { $0.close() }
      router?.suspend()
      token = ""
    }

    private func process(_ data: Data) async -> Data {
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
        guard !busy else {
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
        let result = try await router.call(method, params)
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

  @MainActor
  private final class ControlPeer {
    let connection: NWConnection
    let handler: (Data) async -> Data
    let onClose: () -> Void
    var buffer = Data()
    var timeout: Task<Void, Never>?
    var closed = false
    static let maxRequestBytes = 8 * 1024 * 1024

    init(
      connection: NWConnection, handler: @escaping (Data) async -> Data,
      onClose: @escaping () -> Void
    ) {
      self.connection = connection
      self.handler = handler
      self.onClose = onClose
    }

    func start() {
      connection.start(queue: .main)
      timeout = Task { [weak self] in
        try? await Task.sleep(nanoseconds: 120 * NSEC_PER_SEC)
        guard !Task.isCancelled else { return }
        self?.close()
      }
      receive()
    }

    func receive() {
      connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
        [weak self] data, _, complete, error in
        Task { @MainActor in
          guard let self, !self.closed else { return }
          if let data { self.buffer.append(data) }
          guard self.buffer.count <= Self.maxRequestBytes else {
            self.close()
            return
          }
          if let end = self.buffer.firstIndex(of: 10) {
            let request = Data(self.buffer[..<end])
            self.buffer.removeAll()
            var response = await self.handler(request)
            response.append(10)
            guard !self.closed else { return }
            self.connection.send(
              content: response,
              completion: .contentProcessed { [weak self] _ in
                Task { @MainActor in self?.close() }
              })
          } else if complete || error != nil {
            self.close()
          } else {
            self.receive()
          }
        }
      }
    }

    func close() {
      guard !closed else { return }
      closed = true
      timeout?.cancel()
      timeout = nil
      connection.cancel()
      onClose()
    }
  }
#endif
