#if os(iOS)
  import Foundation
  import Library
  import Libbox

  extension ControlRouter {
    // Only used on the app's public value-type endpoint DTOs, not arbitrary objects.
    static func snapshot(_ value: Any, depth: Int = 0) -> Any {
      guard depth < 12 else { return NSNull() }
      if let value = value as? String { return value }
      if let value = value as? NSNumber { return value }
      let mirror = Mirror(reflecting: value)
      if mirror.displayStyle == .optional {
        return mirror.children.first.map { snapshot($0.value, depth: depth + 1) } ?? NSNull()
      }
      if mirror.displayStyle == .collection {
        return mirror.children.map { snapshot($0.value, depth: depth + 1) }
      }
      guard mirror.displayStyle == .struct else { return String(describing: value) }
      return Dictionary(
        uniqueKeysWithValues: mirror.children.compactMap { item -> (String, Any)? in
          guard let name = item.label else { return nil }
          return (name, snapshot(item.value, depth: depth + 1))
        })
    }

    func registerTools() {
      register(
        "stun_start",
        "Start a STUN test on the selected outbound or directly when VPN is off; poll stun_status.",
        ["server": Self.field("string"), "outbound": Self.field("string")], readOnly: false
      ) { [self] p in
        guard !stun.isRunning else { throw ControlError("busy", "STUN test already running") }
        await stun.loadPreferences()
        if let server = p["server"] as? String { stun.server = server }
        stun.selectedOutbound = p["outbound"] as? String ?? ""
        stun.alert = nil
        let localConnected = try await ExtensionProfile.load()?.status == .connected
        stun.startTest(vpnConnected: CommandTarget.isRemote || localConnected)
        return ["started": true]
      }
      register("stun_status", "Read STUN progress/result/error.") { [self] _ in
        [
          "running": stun.isRunning, "phase": stun.phase, "externalAddress": stun.externalAddr,
          "latencyMs": stun.latencyMs, "natMapping": stun.natMapping,
          "natFiltering": stun.natFiltering, "natTypeSupported": stun.natTypeSupported,
          "error": stun.alert?.message as Any? ?? NSNull(),
        ]
      }
      register("stun_cancel", "Cancel the current STUN test.", readOnly: false) { [self] _ in
        stun.cancel()
        return ["cancelled": true]
      }
      register(
        "network_quality_start",
        "Start a bandwidth/latency test. Requires allowDataUsage=true because it can transfer substantial cellular data. Poll network_quality_status.",
        [
          "allowDataUsage": Self.field("boolean"), "outbound": Self.field("string"),
          "configURL": Self.field("string"), "seconds": Self.field("integer"),
          "serial": Self.field("boolean"), "http3": Self.field("boolean"),
        ], required: ["allowDataUsage"], readOnly: false
      ) { [self] p in
        guard p["allowDataUsage"] as! Bool else {
          throw ControlError("invalid_params", "Explicit data usage consent required")
        }
        guard !quality.isRunning else {
          throw ControlError("busy", "Network quality test already running")
        }
        let seconds = p["seconds"] as? Int ?? 30
        guard let runtime = MaxRuntimeOption(rawValue: seconds) else {
          throw ControlError("invalid_params", "seconds must be 30 or 60")
        }
        await quality.loadPreferences()
        quality.maxRuntime = runtime
        if let url = p["configURL"] as? String { quality.configURL = url }
        quality.selectedOutbound = p["outbound"] as? String ?? ""
        if let serial = p["serial"] as? Bool { quality.serial = serial }
        if let http3 = p["http3"] as? Bool { quality.http3 = http3 }
        quality.alert = nil
        let localConnected = try await ExtensionProfile.load()?.status == .connected
        quality.startTest(vpnConnected: CommandTarget.isRemote || localConnected)
        return ["started": true]
      }
      register("network_quality_status", "Read network quality progress/result/error.") {
        [self] _ in
        [
          "running": quality.isRunning, "phase": quality.phase,
          "idleLatencyMs": quality.idleLatencyMs, "downloadCapacity": quality.downloadCapacity,
          "uploadCapacity": quality.uploadCapacity, "downloadRPM": quality.downloadRPM,
          "uploadRPM": quality.uploadRPM, "error": quality.alert?.message as Any? ?? NSNull(),
        ]
      }
      register("network_quality_cancel", "Cancel network quality testing.", readOnly: false) {
        [self] _ in
        quality.cancel()
        return ["cancelled": true]
      }
      register(
        "endpoints_list",
        "Subscribe/read Tailscale, OpenVPN, OpenConnect or USB/IP endpoint states shown by Tools. Poll until states arrive. Endpoint fields match page data.",
        ["kind": Self.field("string", values: ["tailscale", "openvpn", "openconnect", "usbip"])],
        required: ["kind"]
      ) { [self] p in
        try await coreReady()
        switch p["kind"] as! String {
        case "tailscale":
          tailscale.subscribe()
          return [
            "subscribed": tailscale.isSubscribed, "endpoints": Self.snapshot(tailscale.endpoints),
          ]
        case "openvpn":
          openVPN.subscribe()
          return [
            "subscribed": openVPN.isSubscribed, "endpoints": Self.snapshot(openVPN.endpoints),
          ]
        case "openconnect":
          openConnect.subscribe()
          return [
            "subscribed": openConnect.isSubscribed,
            "endpoints": Self.snapshot(openConnect.endpoints),
          ]
        default:
          usbip.subscribe()
          return ["subscribed": usbip.isSubscribed, "servers": Self.snapshot(usbip.servers)]
        }
      }
      register(
        "tailscale_exit_node",
        "Select a Tailscale exit node by stableID; empty stableID disables it.",
        ["endpoint": Self.field("string"), "stableID": Self.field("string")],
        required: ["endpoint", "stableID"], readOnly: false
      ) { [self] p in
        try await core {
          try $0.setTailscaleExitNode(
            (p["endpoint"] as! String), stableID: (p["stableID"] as! String))
        }
      }
      register(
        "tailscale_logout", "Log out the selected Tailscale endpoint.",
        ["endpoint": Self.field("string")], required: ["endpoint"], readOnly: false,
        destructive: true
      ) { [self] p in try await core { try $0.tailscaleLogout((p["endpoint"] as! String)) } }
      register(
        "tailscale_ping", "Start/stop a peer ping or read results.",
        [
          "action": Self.field("string", values: ["start", "stop", "status"]),
          "endpoint": Self.field("string"), "ip": Self.field("string"),
        ], required: ["action"], readOnly: false
      ) { [self] p in
        if (p["action"] as! String) == "start" {
          try await coreReady()
          guard let endpoint = p["endpoint"] as? String, let ip = p["ip"] as? String else {
            throw ControlError("invalid_params", "endpoint and ip required")
          }
          guard !ping.isRunning else { throw ControlError("busy", "Ping already running") }
          ping.start(endpointTag: endpoint, peerIP: ip)
        } else if (p["action"] as! String) == "stop" {
          ping.stop()
        }
        return [
          "running": ping.isRunning, "hasResult": ping.hasResult, "latencyMs": ping.latencyMs,
          "isDirect": ping.isDirect, "derpRegionCode": ping.derpRegionCode,
          "endpoint": ping.endpoint, "error": ping.pingError,
        ]
      }
      register(
        "openvpn_respond",
        "Respond to an OpenVPN authentication challenge, or cancel it. Credentials go only to the configured VPN endpoint.",
        [
          "endpoint": Self.field("string"), "challengeID": Self.field("string"),
          "username": Self.field("string"), "password": Self.field("string"),
          "secret": Self.field("string"), "cancel": Self.field("boolean"),
        ], required: ["endpoint", "challengeID"], readOnly: false
      ) { [self] p in
        try await core { c in
          if p["cancel"] as? Bool == true {
            try c.cancelOpenVPNChallenge(
              (p["endpoint"] as! String), challengeID: (p["challengeID"] as! String))
          } else {
            let response = LibboxOpenVPNChallengeResponse()
            response.username = p["username"] as? String ?? ""
            response.password = p["password"] as? String ?? ""
            response.secret = p["secret"] as? String ?? ""
            try c.submitOpenVPNChallengeResponse(
              (p["endpoint"] as! String), challengeID: (p["challengeID"] as! String),
              response: response)
          }
        }
      }
      register(
        "openconnect_respond",
        "Respond to an OpenConnect form or browser challenge. Provide values, or finalURL with optional cookies/headers.",
        [
          "endpoint": Self.field("string"), "challengeID": Self.field("string"),
          "values": Self.field("object"), "finalURL": Self.field("string"),
          "cookies": Self.field("object"), "headers": Self.field("object"),
        ], required: ["endpoint", "challengeID"], readOnly: false
      ) { [self] p in
        guard (p["values"] != nil) != (p["finalURL"] != nil) else {
          throw ControlError("invalid_params", "Provide exactly values or finalURL")
        }
        return try await core { client in
          let response: LibboxOpenConnectAuthResponse
          if let values = p["values"] as? [String: String] {
            guard let form = LibboxNewOpenConnectFormValues() else {
              throw ControlError("core_error", "Cannot create form")
            }
            for (key, value) in values { form.add(key, value: value) }
            guard let created = LibboxNewOpenConnectAuthFormResponse(form) else {
              throw ControlError("core_error", "Cannot create response")
            }
            response = created
          } else if let url = p["finalURL"] as? String {
            guard let browser = LibboxNewOpenConnectBrowserResult(url) else {
              throw ControlError("core_error", "Cannot create browser result")
            }
            if let cookies = p["cookies"] as? [String: String] {
              for (name, value) in cookies { browser.addCookie(name, value: value) }
            }
            if let headers = p["headers"] as? [String: String] {
              for (name, value) in headers { browser.addHeader(name, value: value) }
            }
            guard let created = LibboxNewOpenConnectBrowserAuthResponse(browser) else {
              throw ControlError("core_error", "Cannot create response")
            }
            response = created
          } else {
            throw ControlError("invalid_params", "Form values must be strings")
          }
          try client.submitOpenConnectAuthResponse(
            (p["endpoint"] as! String), challengeID: (p["challengeID"] as! String),
            response: response)
        }
      }
      register(
        "openconnect_cancel", "Cancel an OpenConnect authentication challenge.",
        ["endpoint": Self.field("string"), "challengeID": Self.field("string")],
        required: ["endpoint", "challengeID"], readOnly: false
      ) { [self] p in
        try await core {
          try $0.cancelOpenConnectAuthChallenge(
            (p["endpoint"] as! String), challengeID: (p["challengeID"] as! String))
        }
      }
    }
  }
#endif
