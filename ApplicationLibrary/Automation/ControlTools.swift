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

    private static func vpnTarget(_ type: String, _ params: [String: Any]) -> VPNAuthTarget {
      VPNAuthTarget(
        endpointType: type, endpointTag: params["endpoint"] as! String,
        challengeID: params["challengeID"] as! String)
    }

    // Preserve the existing MCP fields while both protocols share one subscription.
    private static func vpnSnapshot(_ endpoint: VPNEndpointStatus) -> [String: Any] {
      let openVPN = endpoint.endpointType == "openvpn-client"
      let key = openVPN ? "challenge" : "authChallenge"
      var result: [String: Any] = [
        "endpointTag": endpoint.endpointTag, "state": endpoint.state, "stateText": endpoint.stateText,
        "error": endpoint.error, "tunnelInfo": NSNull(), key: NSNull(),
      ]
      if endpoint.hasTunnelInfo {
        let info = endpoint.tunnelInfo
        var tunnel: [String: Any] = [
          "server": info.server, "ipv4": info.iPv4, "ipv6": info.iPv6, "dns": info.dns,
          "mtu": info.mtu, "connectedSince": info.connectedSince,
        ]
        if openVPN {
          tunnel["network"] = info.network
          tunnel["cipher"] = info.cipher
        } else {
          tunnel["flavor"] = info.flavor
          tunnel["transport"] = info.transport
        }
        result["tunnelInfo"] = tunnel
      }
      guard endpoint.hasAuthChallenge else { return result }
      let auth = endpoint.authChallenge
      var challenge: [String: Any] = ["id": auth.target.challengeID, "message": auth.message]
      if openVPN {
        let username = auth.form.fields.first { $0.submissionKey == "username" }
        let secret = auth.form.fields.first { $0.submissionKey == "secret" }
        let url = auth.links.urls.first?.url ?? ""
        var kind = auth.hasForm ? (username == nil ? "secret" : "credentials") : "message"
        if !url.isEmpty { kind = "open-url" }
        challenge["kind"] = kind
        challenge["username"] = username?.value ?? auth.username
        challenge["url"] = url
        challenge["secretMessage"] = secret?.label ?? ""
        challenge["echo"] = secret?.kind == "text"
        challenge["previousError"] = auth.error
        challenge["deadline"] = auth.deadline
      } else {
        challenge["banner"] = auth.banner
        challenge["error"] = auth.error
        challenge["form"] = auth.hasForm ? snapshot(auth.form) : NSNull()
        challenge["browser"] = NSNull()
        if auth.hasBrowser {
          let browser = auth.browser
          challenge["browser"] = [
            "url": browser.url, "cacheID": browser.storageID, "finalURL": browser.cookies.finalURL,
            "cookieNames": browser.cookies.names, "earlyCookieNames": browser.cookies.earlyNames,
            "headerNames": browser.headers.required + browser.headers.alternatives,
            "callbackURLPrefixes": browser.callback.prefixes,
          ] as [String: Any]
        }
      }
      result[key] = challenge
      return result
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
        case "openvpn", "openconnect":
          vpn.subscribe()
          let type = p["kind"] as? String == "openvpn" ? "openvpn-client" : "openconnect"
          return [
            "subscribed": vpn.isSubscribed,
            "endpoints": vpn.endpoints.filter { $0.endpointType == type }.map { Self.vpnSnapshot($0) },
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
            (p["endpoint"] as! String), (p["stableID"] as! String))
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
        let target = Self.vpnTarget("openvpn-client", p)
        return try await core { c in
          if p["cancel"] as? Bool == true {
            try c.cancelVPNAuthChallenge(target)
          } else {
            let fields = ["username", "password", "secret"].map {
              VPNFormValue(key: $0, value: p[$0] as? String ?? "")
            }
            try c.submitVPNFormResponse(target, fields)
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
        let target = Self.vpnTarget("openconnect", p)
        return try await core { client in
          if let values = p["values"] as? [String: String] {
            let fields = values.map { VPNFormValue(key: $0.key, value: $0.value) }
            try client.submitVPNFormResponse(target, fields)
          } else if let url = p["finalURL"] as? String {
            let cookies = (p["cookies"] as? [String: String] ?? [:]).map {
              VPNBrowserCookie(name: $0.key, value: $0.value)
            }
            let headers = (p["headers"] as? [String: String] ?? [:]).map {
              VPNBrowserHeader(name: $0.key, values: [$0.value])
            }
            let result = VPNBrowserResult(finalURL: url, cookies: cookies, headers: headers)
            try client.submitVPNBrowserResponse(target, result)
          } else {
            throw ControlError("invalid_params", "Form values must be strings")
          }
        }
      }
      register(
        "openconnect_cancel", "Cancel an OpenConnect authentication challenge.",
        ["endpoint": Self.field("string"), "challengeID": Self.field("string")],
        required: ["endpoint", "challengeID"], readOnly: false
      ) { [self] p in
        let target = Self.vpnTarget("openconnect", p)
        return try await core { try $0.cancelVPNAuthChallenge(target) }
      }
    }
  }
#endif
