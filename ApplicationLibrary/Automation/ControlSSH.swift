#if os(iOS)
  import Foundation
  import Library
  import Libbox

  /// Bounded terminal I/O over the existing verified-host-key SSH transport.
  final class ControlSSH: TailscaleSSHHandler, @unchecked Sendable {
    private let lock = NSLock()
    private var output = Data()
    private var dropped = 0
    private var ready = false
    private var exited = false
    private var exitCode: Int32 = 0
    private var errorMessage = ""
    var session: TailscaleSSHSession?
    var client: Libbox.CommandClient?

    func onAuthBanner(_ message: String) { onOutput(Data(message.utf8)) }
    func onReady() {
      lock.lock()
      ready = true
      lock.unlock()
    }
    func onError(_ message: String) {
      lock.lock()
      errorMessage = message.isEmpty ? "SSH error" : message
      lock.unlock()
    }
    func onExit(_ code: Int32, _ signal: String, _ errorMessage: String) {
      lock.lock()
      exited = true
      exitCode = code
      self.errorMessage = errorMessage.isEmpty ? signal : errorMessage
      lock.unlock()
    }
    func onOutput(_ data: Data) {
      guard !data.isEmpty else { return }
      lock.lock()
      defer { lock.unlock() }
      output.append(data)
      if output.count > 262144 {
        let excess = output.count - 262144
        output.removeFirst(excess)
        dropped += excess
      }
    }
    func read() -> [String: Any] {
      lock.lock()
      defer { lock.unlock() }
      let result: [String: Any] = [
        "base64": output.base64EncodedString(), "droppedBytes": dropped, "ready": ready,
        "exited": exited, "exitCode": exitCode, "error": errorMessage,
      ]
      output.removeAll(keepingCapacity: false)
      return result
    }
    func close() {
      try? session?.close()
      try? client?.disconnect()
      session = nil
      client = nil
    }
  }

  extension ControlRouter {
    func registerSSH() {
      register(
        "ssh_open",
        "Open a Tailscale SSH terminal. hostKeys must be the peer's published keys from endpoints_list; host verification is never disabled. Session closes when app backgrounds.",
        [
          "endpoint": Self.field("string"), "peer": Self.field("string"),
          "username": Self.field("string"),
          "hostKeys": ["type": "array", "items": ["type": "string"]],
          "terminal": Self.field("string"),
        ], required: ["endpoint", "peer", "username", "hostKeys"], readOnly: false
      ) { [self] p in
        try await coreReady()
        guard sshSessions.count < 4 else {
          throw ControlError("limit", "Close an SSH session first (limit 4)")
        }
        guard let keys = p["hostKeys"] as? [String], !keys.isEmpty else {
          throw ControlError("invalid_params", "Published hostKeys are required")
        }
        let options = TailscaleSSHOptions(
          endpointTag: p["endpoint"] as! String, peerAddress: p["peer"] as! String,
          username: p["username"] as! String,
          terminalType: p["terminal"] as? String ?? "xterm-256color",
          columns: 80, rows: 24, widthPixels: 0, heightPixels: 0,
          hostKeys: keys, forwardAgent: false
        )
        let handler = ControlSSH()
        try await BlockingIO.run {
          let c = try CommandTarget.ownedStandaloneClient()
          do {
            guard let session = try c.startTailscaleSSHSession(options, handler) else {
              throw ControlError("core_error", "Unable to start SSH session")
            }
            handler.session = session
            handler.client = c
          } catch {
            try? c.disconnect()
            throw error
          }
        }
        let id = UUID().uuidString
        sshSessions[id] = handler
        return ["session": id]
      }
      register(
        "ssh_read",
        "Consume buffered terminal output as base64, with ready/exit/error and dropped-byte count.",
        ["session": Self.field("string")], required: ["session"], readOnly: false
      ) { [self] p in
        guard let session = sshSessions[(p["session"] as! String)] else {
          throw ControlError("not_found", "SSH session not found")
        }
        return session.read()
      }
      register(
        "ssh_write",
        "Send terminal input bytes (base64). This can execute commands on the remote peer.",
        ["session": Self.field("string"), "base64": Self.field("string")],
        required: ["session", "base64"], readOnly: false, destructive: true
      ) { [self] p in
        guard let session = sshSessions[(p["session"] as! String)]?.session else {
          throw ControlError("not_found", "SSH session not found")
        }
        guard let data = Data(base64Encoded: (p["base64"] as! String)), data.count <= 65536 else {
          throw ControlError("invalid_params", "Invalid base64 or input over 64 KiB")
        }
        try await BlockingIO.run { try session.sendInput(data) }
        return ["sentBytes": data.count]
      }
      register(
        "ssh_resize", "Resize a terminal session.",
        [
          "session": Self.field("string"), "columns": Self.field("integer"),
          "rows": Self.field("integer"),
        ], required: ["session", "columns", "rows"], readOnly: false
      ) { [self] p in
        guard let session = sshSessions[(p["session"] as! String)]?.session else {
          throw ControlError("not_found", "SSH session not found")
        }
        let cols = p["columns"] as! Int
        let rows = p["rows"] as! Int
        guard (1...1000).contains(cols), (1...1000).contains(rows) else {
          throw ControlError("invalid_params", "Invalid terminal size")
        }
        try await BlockingIO.run {
          try session.sendResize(Int32(cols), Int32(rows), 0, 0)
        }
        return ["resized": true]
      }
      register(
        "ssh_close", "Close a terminal session.", ["session": Self.field("string")],
        required: ["session"], readOnly: false
      ) { [self] p in
        guard let session = sshSessions.removeValue(forKey: (p["session"] as! String)) else {
          throw ControlError("not_found", "SSH session not found")
        }
        await BlockingIO.run { session.close() }
        return ["closed": true]
      }
    }
  }
#endif
