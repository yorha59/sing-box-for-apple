#if os(iOS)
  import Foundation
  import Library

  extension ControlRouter {
    struct Setting {
      let read: () async throws -> Any
      let prepare: (Any) throws -> (() async throws -> Void)
      let reset: () async throws -> Void
    }

    func preference<T: Codable & Sendable & Equatable>(_ pref: SharedPreferences.Preference<T>)
      -> Setting
    {
      Setting(
        read: { try Self.json(try await pref.readValue()) },
        prepare: { value in
          let data = try JSONSerialization.data(
            withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
          let decoded = try JSONDecoder().decode(T.self, from: data)
          return {
            try await pref.writeValue(decoded)
            guard try await pref.readValue() == decoded else {
              throw ControlError("write_failed", "Preference readback mismatch")
            }
          }
        }, reset: { try await pref.writeValue(nil) })
    }

    func settings() -> [String: Setting] {
      [
        "includeAllNetworks": preference(SharedPreferences.includeAllNetworks),
        "excludeAPNs": preference(SharedPreferences.excludeAPNs),
        "excludeLocalNetworks": preference(SharedPreferences.excludeLocalNetworks),
        "excludeCellularServices": preference(SharedPreferences.excludeCellularServices),
        "enforceRoutes": preference(SharedPreferences.enforceRoutes),
        "excludeDeviceCommunication": preference(SharedPreferences.excludeDeviceCommunication),
        "maxLogLines": preference(SharedPreferences.maxLogLines),
        "powerReportEnabled": preference(SharedPreferences.powerReportEnabled),
        "systemProxyEnabled": preference(SharedPreferences.systemProxyEnabled),
        "excludeDefaultRoute": preference(SharedPreferences.excludeDefaultRoute),
        "autoRouteUseSubRangesByDefault": preference(
          SharedPreferences.autoRouteUseSubRangesByDefault),
        "excludeAPNsRoute": preference(SharedPreferences.excludeAPNsRoute),
        "connectionStateFilter": preference(SharedPreferences.connectionStateFilter),
        "connectionSort": preference(SharedPreferences.connectionSort),
        "alwaysOn": preference(SharedPreferences.alwaysOn),
        "onDemandEnabled": preference(SharedPreferences.onDemandEnabled),
        "onDemandRules": preference(SharedPreferences.onDemandRules),
        "disableDeprecatedWarnings": preference(SharedPreferences.disableDeprecatedWarnings),
        "nqConfigURL": preference(SharedPreferences.nqConfigURL),
        "nqSerial": preference(SharedPreferences.nqSerial),
        "nqHttp3": preference(SharedPreferences.nqHttp3),
        "nqMaxRuntime": preference(SharedPreferences.nqMaxRuntime),
        "stunServer": preference(SharedPreferences.stunServer),
        "tailscaleSSHRememberedUsernames": preference(
          SharedPreferences.tailscaleSSHRememberedUsernames),
        "tailscaleSSHRememberedTerminalTypes": preference(
          SharedPreferences.tailscaleSSHRememberedTerminalTypes),
        "tailscaleSSHQuickConnectPeers": preference(
          SharedPreferences.tailscaleSSHQuickConnectPeers),
        "tailscaleSSHAlwaysShowSymbolBar": preference(
          SharedPreferences.tailscaleSSHAlwaysShowSymbolBar),
        "tailscaleSSHGhosttyLightTheme": preference(
          SharedPreferences.tailscaleSSHGhosttyLightTheme),
        "tailscaleSSHGhosttyDarkTheme": preference(SharedPreferences.tailscaleSSHGhosttyDarkTheme),
        "tailscaleSSHGhosttyLightConfig": preference(
          SharedPreferences.tailscaleSSHGhosttyLightConfig),
        "tailscaleSSHGhosttyDarkConfig": preference(
          SharedPreferences.tailscaleSSHGhosttyDarkConfig),
        "tailscaleSSHTerminalFontFollowTheme": preference(
          SharedPreferences.tailscaleSSHTerminalFontFollowTheme),
        "tailscaleSSHTerminalFontFamily": preference(
          SharedPreferences.tailscaleSSHTerminalFontFamily),
        "tailscaleSSHTerminalFontSize": preference(SharedPreferences.tailscaleSSHTerminalFontSize),
        "enabledDashboardCards": preference(SharedPreferences.enabledDashboardCards),
        "dashboardCardOrder": preference(SharedPreferences.dashboardCardOrder),
      ]
    }

    func applySettings(_ keys: Set<String>) async throws {
      if let profile = try await ExtensionProfile.load() {
        if !keys.isDisjoint(with: [
          "includeAllNetworks", "excludeAPNs", "excludeLocalNetworks", "excludeCellularServices",
          "enforceRoutes", "excludeDeviceCommunication",
        ]) {
          try await profile.updateProtocolConfiguration()
        }
        if !keys.isDisjoint(with: ["alwaysOn", "onDemandEnabled", "onDemandRules"]) {
          let alwaysOn = await SharedPreferences.alwaysOn.get()
          let enabled = await SharedPreferences.onDemandEnabled.get()
          try await profile.updateOnDemand(enabled: alwaysOn || enabled, useDefaultRules: alwaysOn)
        }
      }
    }

    func registerSettings() {
      register(
        "settings_get",
        "Read editable core, packet tunnel, on-demand rules, profile overrides, dashboard and tool preferences. Keys/types match settings_write."
      ) { [self] _ in
        var values: [String: Any] = [:]
        for (key, setting) in settings() { values[key] = try await setting.read() }
        return [
          "values": values,
          "note":
            "Routing/core overrides take effect on VPN restart. onDemandRules uses the app's Codable rule structure.",
        ]
      }
      register(
        "settings_write",
        "Validate all supplied preferences, then save and apply VPN manager settings. Partial storage failures are reported; read back after errors. Core overrides require vpn_control restart.",
        ["values": Self.field("object")], required: ["values"], readOnly: false
      ) { [self] p in
        let values = p["values"] as! [String: Any]
        let available = settings()
        var prepared: [() async throws -> Void] = []
        for key in values.keys.sorted() {
          guard let setting = available[key] else {
            throw ControlError("invalid_params", "Unknown setting: \(key)")
          }
          if key == "maxLogLines", let n = values[key] as? Int, !(1...10000).contains(n) {
            throw ControlError("invalid_params", "maxLogLines must be 1...10000")
          }
          if key == "nqMaxRuntime", let n = values[key] as? Int, ![30, 60].contains(n) {
            throw ControlError("invalid_params", "nqMaxRuntime must be 30 or 60")
          }
          prepared.append(try setting.prepare(values[key]!))
        }
        for write in prepared { try await write() }
        try await applySettings(Set(values.keys))
        return ["saved": values.keys.sorted(), "restartRequired": true]
      }
      register(
        "settings_reset", "Reset explicitly named preferences to app defaults.",
        ["names": ["type": "array", "items": ["type": "string"]]], required: ["names"],
        readOnly: false, destructive: true
      ) { [self] p in
        guard let names = p["names"] as? [String], names.allSatisfy({ settings()[$0] != nil })
        else { throw ControlError("invalid_params", "Unknown setting name") }
        for name in names { try await settings()[name]!.reset() }
        try await applySettings(Set(names))
        return ["reset": names]
      }
      register(
        "target_select",
        "Select local (id=0) or a saved remote core for dashboard, groups, connections, logs and endpoint tools. VPN/profile/report/settings operations remain on this phone. Closes active diagnostic/terminal/file sessions.",
        ["id": Self.field("integer")], required: ["id"], readOnly: false
      ) { [self] p in
        let id = p["id"] as! Int64
        let remote: RemoteServer?
        if id == 0 {
          remote = nil
        } else {
          guard let server = try await RemoteServerManager.get(id) else {
            throw ControlError("not_found", "Remote server not found")
          }
          remote = server
        }
        suspend()
        if let remote {
          environments.enterRemoteControl(remote)
        } else {
          environments.exitRemoteControl()
        }
        return ["targetID": id, "target": remote?.displayName ?? "local"]
      }
      register(
        "remote_servers_list", "List saved remote control servers. Secrets are not returned."
      ) { _ in
        try await RemoteServerManager.list().map {
          [
            "id": $0.mustID, "name": $0.displayName, "url": $0.url, "order": $0.order,
            "hasSecret": !$0.secret.isEmpty,
          ] as [String: Any]
        }
      }
      register(
        "remote_servers_save",
        "Add or edit a saved remote control server; omit id to create. Does not switch the local MCP target.",
        [
          "id": Self.field("integer"), "name": Self.field("string"), "url": Self.field("string"),
          "secret": Self.field("string"),
        ], required: ["url"], readOnly: false
      ) { p in
        let server: RemoteServer
        if let id = p["id"] as? Int64 {
          guard let found = try await RemoteServerManager.get(id) else {
            throw ControlError("not_found", "Remote server not found")
          }
          server = found
        } else {
          server = RemoteServer()
        }
        server.url = RemoteServer.normalizeURL((p["url"] as! String))
        if let name = p["name"] as? String { server.name = name }
        if let secret = p["secret"] as? String { server.secret = secret }
        if server.id == nil {
          try await RemoteServerManager.create(server)
        } else {
          try await RemoteServerManager.update(server)
        }
        return ["id": server.mustID]
      }
      register(
        "remote_servers_probe", "Test a saved remote server's reachability without selecting it.",
        ["id": Self.field("integer")], required: ["id"]
      ) { p in
        guard let server = try await RemoteServerManager.get(p["id"] as! Int64) else {
          throw ControlError("not_found", "Remote server not found")
        }
        let url = server.url
        let secret = server.secret
        return ["reachable": await BlockingIO.run { CommandTarget.probe(url: url, secret: secret) }]
      }
      register(
        "remote_servers_delete", "Delete a saved remote control server.",
        ["id": Self.field("integer")], required: ["id"], readOnly: false, destructive: true
      ) { p in ["deleted": try await RemoteServerManager.delete(by: [p["id"] as! Int64])] }
    }
  }
#endif
