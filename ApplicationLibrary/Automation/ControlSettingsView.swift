#if os(iOS)
  import SwiftUI
  import Library

  struct ControlSettingsView: View {
    @ObservedObject private var server = ControlServer.shared
    @State private var confirmReset = false
    @State private var copied = false

    var body: some View {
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
          Text("开启后，已配对设备可以通过局域网操作此 App。关闭立即断开所有连接。请保持 App 在前台；进入后台后暂停监听。")
        }
        if server.lanEnabled {
          Section("LAN 地址") {
            if server.addresses.isEmpty {
              Text("尚未发现 Wi-Fi 或有线网络地址。请连接局域网，并允许本地网络访问。")
                .foregroundStyle(.secondary)
            }
            ForEach(server.addresses) { address in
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
  }
#endif
