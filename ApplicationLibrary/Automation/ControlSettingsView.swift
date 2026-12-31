#if os(iOS)
  import Foundation
  import SwiftUI
  import Library
  import Perception

  struct ControlSettingsView: View {
    @ObservedObject private var server = ControlServer.shared
    @State private var confirmReset = false
    @EnvironmentModel private var tailscale: TailscaleStatusViewModel
    @EnvironmentModel private var environments: ExtensionEnvironments
    @State private var tailnetPort: Int?
    @State private var rulesPreview: TailnetRules.Preview?
    @State private var rulesSummary: String?
    @State private var preferenceError: String?
    @State private var saving = false
    @State private var copied = false

    var body: some View {
      WithPerceptionTracking { settingsForm }
    }

    private var settingsForm: some View {
      Form {
        Section {
          Toggle(
            "MCP Open", isOn: Binding(get: { server.isEnabled }, set: { server.setLANEnabled($0) }))
          HStack {
            Text("状态")
            Spacer()
            Text(server.status).foregroundStyle(.secondary)
          }
          if let error = server.errorMessage {
            Text(error).foregroundStyle(.red).textSelection(.enabled)
          }
        } footer: {
          Text("开启后，已配对设备可以通过局域网或已配置的 Tailscale 操作此 App。关闭后立即断开 MCP 连接。请在前台发起命令。切到后台后仅尝试完成已启动的短时连接采集，系统可能提前中断。")
        }
        if server.lanEnabled || (tailnetPort ?? 0) != 0 || localEndpoint != nil || rulesSummary != nil {
          Section {
            Toggle("内置 Tailscale", isOn: Binding(
              get: { (tailnetPort ?? 0) != 0 },
              set: { setTailnet($0) }))
              .disabled(tailnetPort == nil || saving || environments.remoteServer != nil
                || (!server.lanEnabled && tailnetPort == 0))
            if server.lanEnabled {
              Button("使用远程规则", action: previewRules)
                .disabled(tailnetPort == nil || saving || environments.remoteServer != nil)
                .alert("确认使用远程规则", isPresented: Binding(
                  get: { rulesPreview != nil },
                  set: { if !$0 { rulesPreview = nil } }
                ), presenting: rulesPreview) { rules in
                  Button("确认启用") { setTailnet(true, rules: rules) }
                  Button("取消", role: .cancel) {}
                } message: { rules in
                  Text(verbatim: confirmationMessage(rules))
                }
            }
            if let rulesSummary {
              Text(verbatim: rulesSummary).foregroundStyle(.secondary)
            }
            if let preferenceError {
              Text(preferenceError).foregroundStyle(.red)
            }
            if let endpoint = localEndpoint {
              Text(endpoint.stateText)
              if server.lanEnabled, endpoint.backendState == "Running" {
                ForEach(endpoint.selfPeer?.tailscaleIPs ?? [], id: \.self) { ip in
                  pairingRow(ControlLAN.Address(interface: endpoint.endpointTag, host: ip))
                }
              }
            }
          } footer: {
            Text("更改后请重启 sing-box 隧道。首次使用请在工具 → Tailscale 登录 ios-mcp-tailnet。关闭 MCP 仅停止 MCP 监听。要撤销远程规则并停止 WDA 转发，请关闭内置 Tailscale 并重启隧道。")
          }
        }
        if server.lanEnabled {
          Section("LAN 地址") {
            if server.addresses.isEmpty {
              Text("尚未发现 Wi-Fi 或有线网络地址。请连接局域网，并允许本地网络访问。")
                .foregroundStyle(.secondary)
            }
            ForEach(server.addresses) { address in
              pairingRow(address)
            }
          }
          Section {
            Button("重置配对密钥", role: .destructive) { confirmReset = true }
          } footer: {
            Text(
              "配对配置包含控制此 App 的密钥，仅分享给自己的可信设备。重置后，旧配置立即失效。连接使用 TLS 加密，地址不是浏览器网页。Mac 端 LAN 桥接需要 Python 3.13 或更新版本。"
            )
          }
        }
      }
      .navigationTitle("MCP")
      .task { await loadTailnet() }
      .alert("已复制配对配置", isPresented: $copied) {
        Button("好", role: .cancel) {}
      } message: {
        Text("请保存为私有 JSON 文件，供 MCP 桥接程序使用。剪贴板将在 5 分钟后过期。")
      }
      .confirmationDialog(
        "重置后所有已配对客户端需重新配置。", isPresented: $confirmReset, titleVisibility: .visible
      ) {
        Button("重置配对密钥", role: .destructive) { server.rotatePairingKey() }
      }
    }

    private func loadTailnet() async {
      tailnetPort = await SharedPreferences.mcpTailnetPort.get()
      rulesSummary = await TailnetRules.summary()
    }

    private func previewRules() {
      saving = true
      preferenceError = nil
      Task {
        defer { saving = false }
        do {
          let rules = try await TailnetRules.preview()
          guard server.lanEnabled, environments.remoteServer == nil else { return }
          guard rules.enabled else {
            preferenceError = "当前订阅未启用远程规则。"
            return
          }
          rulesPreview = rules
        } catch {
          preferenceError = "无法读取远程规则，请检查当前订阅和网络后重试。"
        }
      }
    }

    private func confirmationMessage(_ rules: TailnetRules.Preview) -> String {
      let name = rules.name.rangeOfCharacter(from: CharacterSet(charactersIn: "/:?@#\r\n")) == nil
        ? rules.name : "当前订阅"
      let mcp = rules.mcp ? "允许跨网 MCP" : "不允许跨网 MCP"
      let wda = rules.wdaPeers.isEmpty
        ? "不允许 WDA 转发。"
        : "允许以下 Mac 通过 WDA 控制本机\n\(rules.wdaPeers.joined(separator: "\n"))\nWDA 无身份认证，仅授权可信的 Mac。"
      let subnets = rules.subnetRoutes.isEmpty ? ""
        : "\n允许通过 Tailscale 访问远端子网（TCP/UDP）\n" + rules.subnetRoutes.joined(separator: "、")
      let nodes = rules.routePeers ? "\n允许访问已知 Tailscale 节点（TCP/UDP）。" : ""
      return "\(name) · \(mcp)\n\(wda)\(subnets)\(nodes)\n\n确认后将开启内置 Tailscale。重启 sing-box 隧道后生效。"
    }

    private func setTailnet(_ enabled: Bool, rules: TailnetRules.Preview? = nil) {
      saving = true
      preferenceError = nil
      Task {
        defer { saving = false }
        do {
          if !enabled {
            try await TailnetRules.disable()
          } else if let rules {
            try await TailnetRules.enable(rules, port: Int(server.port))
          } else {
            try await SharedPreferences.mcpTailnetPort.writeValue(Int(server.port))
          }
        } catch {
          preferenceError = "无法保存设置，请检查当前订阅后重试。"
        }
        await loadTailnet()
      }
    }

    private var localEndpoint: TailscaleEndpointData? {
      guard environments.remoteServer == nil else { return nil }
      return tailscale.endpoints.first { $0.endpointTag == MCPTailnet.tag }
    }

    private func pairingRow(_ address: ControlLAN.Address) -> some View {
      VStack(alignment: .leading, spacing: 8) {
        Text(address.endpoint(port: server.port)).font(.system(.body, design: .monospaced))
          .textSelection(.enabled)
        Text(address.interface).font(.caption).foregroundStyle(.secondary)
        Button("复制配对配置") {
          UIPasteboard.general.setItems(
            [[UIPasteboard.typeAutomatic: server.pairingConfiguration(host: address.host)]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(300)])
          copied = true
        }
        if #available(iOS 16.0, *) {
          ShareLink("分享配对配置", item: server.pairingConfiguration(host: address.host))
        }
      }
    }
  }
#endif
