#if os(iOS)
  import Foundation
  import Library
  import Libbox
  import NetworkExtension

  struct ControlError: Error {
    let kind: String
    let message: String
    init(_ kind: String, _ message: String) {
      self.kind = kind
      self.message = message
    }
  }

  @MainActor
  final class ControlRouter {
    let environments: ExtensionEnvironments
    let client = CommandClient(
      [.status, .groups, .connections, .log, .clashMode, .outbounds], logMaxLines: 1000,
      localOnly: false)
    let stun = STUNTestViewModel()
    let quality = NetworkQualityViewModel()
    let tailscale = TailscaleStatusViewModel()
    let openVPN = OpenVPNStatusViewModel()
    let openConnect = OpenConnectStatusViewModel()
    let usbip = USBIPStatusViewModel()
    let ping = TailscalePingViewModel()
    let inbox = TaildropInboxViewModel()
    let sender = TaildropSendManager()
    var inboxEndpoints = Set<String>()
    let fileRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
      "control-" + UUID().uuidString)
    var files: [String: URL] = [:]
    var jobs: [String: ControlJob] = [:]
    var sshSessions: [String: ControlSSH] = [:]
    var commands: [String: Command] = [:]

    struct Command {
      let description: String
      let schema: [String: Any]
      let readOnly: Bool
      let destructive: Bool
      let run: ([String: Any]) async throws -> Any
    }

    init(environments: ExtensionEnvironments) {
      self.environments = environments
      registerCore()
      registerProfiles()
      registerReports()
      registerSettings()
      registerTools()
      registerSSH()
      registerFiles()
      registerMaintenance()
    }

    func suspend() {
      jobs.values.forEach { $0.task?.cancel() }
      jobs.removeAll()
      inboxEndpoints.forEach { inbox.close(endpointTag: $0) }
      inboxEndpoints.removeAll()
      for session in sender.sendingSessions { sender.cancel(sessionID: session.id) }
      let temporaryFiles = Array(files.values)
      files.removeAll()
      Task.detached { for file in temporaryFiles { try? FileManager.default.removeItem(at: file) } }
      client.disconnect()
      stun.cancel()
      quality.cancel()
      tailscale.cancel()
      openVPN.cancel()
      openConnect.cancel()
      usbip.cancel()
      ping.stop()
      let sessions = Array(sshSessions.values)
      sshSessions.removeAll()
      Task.detached { sessions.forEach { $0.close() } }
    }

    func register(
      _ name: String, _ description: String, _ fields: [String: Any] = [:], required: [String] = [],
      readOnly: Bool = true, destructive: Bool = false,
      run: @escaping ([String: Any]) async throws -> Any
    ) {
      commands[name] = Command(
        description: description,
        schema: [
          "type": "object", "properties": fields, "required": required,
          "additionalProperties": false,
        ], readOnly: readOnly, destructive: destructive, run: run)
    }

    static func field(_ type: String, _ description: String = "", values: [String]? = nil)
      -> [String: Any]
    {
      var schema: [String: Any] = ["type": type, "description": description]
      if let values { schema["enum"] = values }
      return schema
    }

    func call(_ method: String, _ params: [String: Any]) async throws -> Any {
      if method == "tools/list" {
        return [
          "tools": commands.keys.sorted().map { name -> [String: Any] in
            let command = commands[name]!
            return [
              "name": name, "description": command.description, "inputSchema": command.schema,
              "annotations": [
                "readOnlyHint": command.readOnly, "destructiveHint": command.destructive,
                "openWorldHint": true,
              ],
            ]
          }
        ]
      }
      guard let command = commands[method] else {
        throw ControlError("method_not_found", "Unknown command: \(method)")
      }
      let fields = command.schema["properties"] as! [String: Any]
      for key in params.keys where fields[key] == nil {
        throw ControlError("invalid_params", "Unknown parameter: \(key)")
      }
      for key in command.schema["required"] as! [String] where params[key] == nil {
        throw ControlError("invalid_params", "Missing parameter: \(key)")
      }
      for (key, value) in params {
        let schema = fields[key] as! [String: Any]
        let type = schema["type"] as! String
        let isBool = (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
        let valid: Bool
        switch type {
        case "string": valid = value is String
        case "boolean": valid = isBool
        case "integer":
          valid =
            !isBool
            && (value as? NSNumber).map {
              $0.doubleValue.isFinite && $0.doubleValue.rounded() == $0.doubleValue
                && abs($0.doubleValue) < 9_007_199_254_740_992
            } == true
        case "number": valid = !isBool && value is NSNumber
        case "object": valid = value is [String: Any]
        case "array": valid = value is [Any]
        default: valid = false
        }
        guard valid else { throw ControlError("invalid_params", "\(key) must be \(type)") }
        if let values = schema["enum"] as? [String], let text = value as? String,
          !values.contains(text)
        {
          throw ControlError("invalid_params", "Invalid \(key)")
        }
      }
      return try await command.run(params)
    }

    func coreReady() async throws {
      let localConnected = try await ExtensionProfile.load()?.status == .connected
      guard CommandTarget.isRemote || localConnected else {
        throw ControlError("vpn_not_connected", "VPN must be connected or a remote target selected")
      }
      // A tunnel restart drops the command channel and its old status stream.
      if !client.isConnected && tailscale.isSubscribed {
        tailscale.cancel()
      }
      client.connect()
      for _ in 0..<30 {
        if client.isConnected { return }
        try await Task.sleep(nanoseconds: 100_000_000)
      }
      throw ControlError("core_unavailable", "Core command channel is not ready")
    }

    func core(_ action: @escaping (LibboxCommandClient) throws -> Void) async throws -> Any {
      try await coreReady()
      try await BlockingIO.run {
        let client = try CommandTarget.ownedStandaloneClient()
        defer { try? client.disconnect() }
        try action(client)
      }
      return ["accepted": true, "target": CommandTarget.remoteServer?.displayName ?? "local"]
    }

    func registerCore() {
      register(
        "app_status",
        "App/core versions, foreground control limits and local VPN status. No UI inspection."
      ) { _ in
        let profile = try await ExtensionProfile.load()
        return [
          "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "",
          "build": Bundle.main.infoDictionary?["CFBundleVersion"] ?? "", "core": LibboxVersion(),
          "vpnStatus": profile?.status.rawValue ?? 0,
          "selectedProfileID": await SharedPreferences.selectedProfileID.get(),
          "control": [
            "foregroundOnly": true, "loopbackOnly": !ControlServer.shared.lanEnabled,
            "transport": ControlServer.shared.lanEnabled ? "lan-tls-psk" : "usb",
            "addresses": ControlServer.shared.addresses.map { ["host": $0.host, "interface": $0.interface, "endpoint": $0.endpoint(port: ControlServer.shared.port)] },
            "coreTarget": CommandTarget.remoteServer?.displayName ?? "local",
          ],
          "limitations": [
            "System authorization, camera capture and share-sheet destinations require the user",
            "Start commands in foreground. Only an in-flight diagnostics_capture may finish in background",
            "Debug crash triggers are intentionally not exposed",
          ],
        ] as [String: Any]
      }
      register(
        "vpn_control",
        "Install VPN configuration, start, stop, restart or reload the local VPN. Installation can require iOS user approval; read app_status to verify completion.",
        [
          "action": Self.field("string", values: ["install", "start", "stop", "restart", "reload"])
        ], required: ["action"], readOnly: false
      ) { [self] p in
        let action = (p["action"] as! String)
        if action == "install" {
          try await ExtensionProfile.install()
        } else {
          guard let profile = try await ExtensionProfile.load() else {
            throw ControlError("vpn_not_installed", "Install the VPN configuration first")
          }
          switch action {
          case "start": try await profile.start()
          case "stop": try await profile.stop()
          case "restart":
            // This short-lived profile must observe disconnect before restart can start it again.
            profile.register()
            try await profile.restart()
          default: try await profile.reloadService()
          }
        }
        await environments.reload()
        return ["accepted": true, "action": action]
      }
      register(
        "system_proxy_get", "Read system proxy availability and state on the selected target."
      ) { [self] _ in
        try await coreReady()
        return try await BlockingIO.run {
          let client = try CommandTarget.ownedStandaloneClient()
          defer { try? client.disconnect() }
          let status = try client.getSystemProxyStatus()
          return ["available": status.available, "enabled": status.enabled]
        }
      }
      register(
        "system_proxy_set",
        "Toggle system proxy on the selected target. Local changes also persist across VPN restarts.",
        ["enabled": Self.field("boolean")], required: ["enabled"], readOnly: false
      ) { [self] p in
        let enabled = p["enabled"] as! Bool
        let result = try await core { try $0.setSystemProxyEnabled(enabled) }
        if !CommandTarget.isRemote {
          try await SharedPreferences.systemProxyEnabled.writeValue(enabled)
        }
        return result
      }
      register(
        "dashboard_get",
        "Live selected-target traffic, memory, goroutines, modes, node groups and outbounds."
      ) { [self] _ in
        try await coreReady()
        var result: [String: Any] = [
          "mode": client.clashMode, "modes": client.clashModeList,
          "groups": try Self.json(client.groups ?? []),
        ]
        if let s = client.status {
          result["status"] = [
            "memory": s.memory, "goroutines": Int64(s.goroutines),
            "connectionsIn": Int64(s.connectionsIn), "connectionsOut": Int64(s.connectionsOut),
            "uplink": s.uplink, "downlink": s.downlink, "uplinkTotal": s.uplinkTotal,
            "downlinkTotal": s.downlinkTotal,
          ]
        }
        result["ready"] = client.status != nil
        return result
      }
      register(
        "groups_select", "Select an outbound in a selected-target selector group.",
        ["group": Self.field("string"), "outbound": Self.field("string")],
        required: ["group", "outbound"], readOnly: false
      ) { [self] p in
        try await core {
          try $0.selectOutbound((p["group"] as! String), outboundTag: (p["outbound"] as! String))
        }
      }
      register(
        "groups_test",
        "Start URL delay testing for an outbound/group; poll dashboard_get for results.",
        ["tag": Self.field("string")], required: ["tag"], readOnly: false
      ) { [self] p in try await core { try $0.urlTest((p["tag"] as! String)) } }
      register(
        "groups_expand", "Persist the node group's expanded state.",
        ["tag": Self.field("string"), "expanded": Self.field("boolean")],
        required: ["tag", "expanded"], readOnly: false
      ) { [self] p in
        try await core {
          try $0.setGroupExpand((p["tag"] as! String), isExpand: p["expanded"] as! Bool)
        }
      }
      register(
        "mode_set", "Set local routing mode (use dashboard_get.modes for valid values).",
        ["mode": Self.field("string")], required: ["mode"], readOnly: false
      ) { [self] p in try await core { try $0.setClashMode((p["mode"] as! String)) } }
      register(
        "diagnostics_capture",
        "Start in foreground. Sample local VPN connections for 0–20 seconds, including recent history (0–300 seconds). iOS may interrupt background execution.",
        ["seconds": Self.field("integer"), "lookback": Self.field("integer"),
         "search": Self.field("string"), "limit": Self.field("integer")]
      ) { p in
        let seconds = p["seconds"] as? Int ?? 15
        let lookback = p["lookback"] as? Int ?? 0
        guard (0...20).contains(seconds), (0...300).contains(lookback) else {
          throw ControlError("invalid_params", "seconds must be 0–20 and lookback 0–300")
        }
        guard try await ExtensionProfile.load()?.status == .connected else {
          throw ControlError("vpn_not_connected", "Local VPN must be connected")
        }
        let client = CommandClient([.connections], logMaxLines: 0, localOnly: true)
        client.connectionStateFilter = .all
        let start = Int64(Date().timeIntervalSince1970 * 1000)
        let earliest = start - Int64(lookback * 1000)
        client.connect()
        defer { client.disconnect() }
        for _ in 0..<30 {
          if client.connections != nil { break }
          try await Task.sleep(nanoseconds: 100_000_000)
        }
        guard client.connections != nil else {
          throw ControlError("core_unavailable", "Local connection history unavailable")
        }
        let query = (p["search"] as? String ?? "").lowercased()
        let limit = Self.limit(p)
        var matches: [LibboxConnection] = []
        var samples: [[String: Any]] = []
        for tick in 0...seconds {
          if tick > 0 { try await Task.sleep(nanoseconds: NSEC_PER_SEC) }
          try Task.checkCancellation()
          guard client.isConnected else { throw ControlError("core_unavailable", "Local VPN disconnected") }
          matches = (client.connections ?? []).filter { c in
            (c.closedAt == 0 || c.closedAt >= earliest)
              && (query.isEmpty || "\(c.domain) \(c.destination) \(c.outbound) \(c.rule)".lowercased().contains(query))
          }
          samples.append(["time": Int64(Date().timeIntervalSince1970 * 1000), "count": matches.count,
                          "active": matches.filter { $0.closedAt == 0 }.count])
        }
        matches.sort { $0.createdAt > $1.createdAt }
        return ["startedAt": start, "since": earliest, "samples": samples, "total": matches.count,
                "items": matches.prefix(limit).map { c -> [String: Any] in
                  ["id": c.id_, "domain": c.domain, "destination": c.destination,
                   "network": c.network, "outbound": c.outbound, "rule": c.rule,
                   "createdAt": c.createdAt, "closedAt": c.closedAt, "uplinkTotal": c.uplinkTotal,
                   "downlinkTotal": c.downlinkTotal]
                }] as [String: Any]
      }
      register(
        "connections_list",
        "List/search local connections; state is active, closed or all. Results include routing rule/outbound.",
        [
          "search": Self.field("string"),
          "state": Self.field("string", values: ["active", "closed", "all"]),
          "limit": Self.field("integer"),
        ]
      ) { [self] p in
        try await coreReady()
        client.connectionStateFilter = .all
        client.filterConnectionsNow()
        let query = (p["search"] as? String ?? "").lowercased()
        let state = p["state"] as? String ?? "active"
        let items = (client.connections ?? []).filter { c in
          (state == "all" || (state == "active" ? c.closedAt == 0 : c.closedAt != 0))
            && (query.isEmpty
              || "\(c.domain) \(c.destination) \(c.outbound) \(c.rule)".lowercased().contains(query))
        }
        return [
          "ready": client.connections != nil, "total": items.count,
          "items": items.prefix(Self.limit(p)).map { c -> [String: Any] in
            [
              "id": c.id_, "domain": c.domain, "source": c.source, "destination": c.destination,
              "network": c.network, "ipVersion": c.ipVersion, "inbound": c.inbound,
              "outbound": c.outbound, "rule": c.rule, "createdAt": c.createdAt,
              "closedAt": c.closedAt, "uplinkTotal": c.uplinkTotal,
              "downlinkTotal": c.downlinkTotal,
            ]
          },
        ]
      }
      register(
        "connections_close", "Close one connection by id, or all when all=true.",
        ["id": Self.field("string"), "all": Self.field("boolean")], readOnly: false,
        destructive: true
      ) { [self] p in
        guard (p["all"] as? Bool == true) != (p["id"] != nil) else {
          throw ControlError("invalid_params", "Provide exactly id or all=true")
        }
        return try await core { c in
          if let id = p["id"] as? String {
            try c.closeConnection(id)
          } else {
            try c.closeConnections()
          }
        }
      }
      register(
        "logs_read", "Read bounded selected core log backlog, optionally search/filter level.",
        [
          "search": Self.field("string"), "level": Self.field("integer"),
          "limit": Self.field("integer"),
        ]
      ) { [self] p in
        try await coreReady()
        let search = p["search"] as? String ?? ""
        let lines = client.logBuffer.entries.filter {
          (search.isEmpty || $0.message.localizedCaseInsensitiveContains(search))
            && (p["level"] as? Int == nil || $0.level <= p["level"] as! Int)
        }
        return [
          "ready": client.initialLogsReceived, "dropped": client.logBuffer.droppedCount,
          "entries": lines.suffix(Self.limit(p)).map {
            ["level": $0.level, "message": $0.message] as [String: Any]
          },
        ]
      }
      register(
        "logs_clear", "Clear the local displayed log buffers (not disk reports).", readOnly: false,
        destructive: true
      ) { [self] _ in
        client.clearLogs()
        environments.commandClient.clearLogs()
        return ["cleared": true]
      }
    }

    static func limit(_ p: [String: Any]) -> Int { max(1, min(p["limit"] as? Int ?? 200, 1000)) }
    static func json<T: Encodable>(_ value: T) throws -> Any {
      try JSONSerialization.jsonObject(
        with: JSONEncoder().encode(value), options: .fragmentsAllowed)
    }
  }
#endif
