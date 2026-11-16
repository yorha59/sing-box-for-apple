#if os(iOS)
  import Foundation
  import Library
  import Libbox

  extension ControlRouter {
    func workingPath(_ relative: String) throws -> URL {
      guard !relative.hasPrefix("/"), !relative.split(separator: "/").contains("..") else {
        throw ControlError("invalid_params", "Relative working-directory path required")
      }
      let root = FilePath.workingDirectory.resolvingSymlinksInPath().standardizedFileURL
      let result = root.appendingPathComponent(relative).resolvingSymlinksInPath()
        .standardizedFileURL
      guard result == root || result.path.hasPrefix(root.path + "/") else {
        throw ControlError("invalid_params", "Path escapes working directory")
      }
      return result
    }

    func registerMaintenance() {
      register("app_info", "Language choices, version information and About page links.") { _ in
        [
          "language": ApplicationLocale.selectedIdentifier as Any? ?? NSNull(),
          "languages": Bundle.main.localizations, "core": LibboxVersion(),
          "documentation": "https://sing-box.sagernet.org/",
          "changelog": "https://sing-box.sagernet.org/changelog/",
          "source": "https://github.com/SagerNet/sing-box", "platform": "iOS",
        ]
      }
      register(
        "app_language",
        "Set application language; empty string follows system. Requires app relaunch.",
        ["language": Self.field("string")], required: ["language"], readOnly: false
      ) { p in
        let value = (p["language"] as! String)
        guard value.isEmpty || Bundle.main.localizations.contains(value) else {
          throw ControlError("invalid_params", "Use a language from app_info")
        }
        ApplicationLocale.setSelectedIdentifier(value.isEmpty ? nil : value)
        return ["restartRequired": true]
      }
      register(
        "cache_clear",
        "Clear app cache while preserving the core working directory and stored profiles, same scope as Settings > Clear Cache.",
        readOnly: false, destructive: true
      ) { _ in
        try await BlockingIO.run {
          let items = try FileManager.default.contentsOfDirectory(
            at: FilePath.cacheDirectory, includingPropertiesForKeys: nil)
          var count = 0
          for item in items
          where item.lastPathComponent != FilePath.workingDirectory.lastPathComponent {
            try FileManager.default.removeItem(at: item)
            count += 1
          }
          return ["deletedEntries": count]
        }
      }
      register(
        "working_list",
        "Browse the core working directory without the Files app. May contain sensitive diagnostic data.",
        ["path": Self.field("string")]
      ) { [self] p in
        let dir = try workingPath(p["path"] as? String ?? "")
        return try await BlockingIO.run {
          try FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey]
          ).map { file -> [String: Any] in
            let values = try file.resourceValues(forKeys: [
              .isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey,
            ])
            return [
              "name": file.lastPathComponent, "directory": values.isDirectory ?? false,
              "symlink": values.isSymbolicLink ?? false, "bytes": values.fileSize ?? 0,
            ]
          }
        }
      }
      register(
        "working_read", "Read a bounded 256 KiB chunk of a core working file as base64.",
        ["path": Self.field("string"), "offset": Self.field("integer")], required: ["path"]
      ) { [self] p in
        let file = try workingPath((p["path"] as! String))
        let offset = p["offset"] as? Int ?? 0
        guard offset >= 0,
          try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else {
          throw ControlError("invalid_params", "Regular file and nonnegative offset required")
        }
        return try await BlockingIO.run {
          let handle = try FileHandle(forReadingFrom: file)
          defer { try? handle.close() }
          let size = try handle.seekToEnd()
          guard UInt64(offset) <= size else {
            throw ControlError("invalid_params", "Offset past end")
          }
          try handle.seek(toOffset: UInt64(offset))
          let data = try handle.read(upToCount: 262144) ?? Data()
          return [
            "base64": data.base64EncodedString(), "nextOffset": offset + data.count,
            "totalBytes": size, "eof": UInt64(offset + data.count) >= size,
          ] as [String: Any]
        }
      }
      register(
        "working_destroy",
        "Destroy core working data including reports/cache. Requires stopped local VPN and confirmation=destroy-working-data. Stored profiles are outside this directory.",
        ["confirmation": Self.field("string")], required: ["confirmation"], readOnly: false,
        destructive: true
      ) { [self] p in
        guard (p["confirmation"] as! String) == "destroy-working-data" else {
          throw ControlError("invalid_params", "Confirmation mismatch")
        }
        let status = try await ExtensionProfile.load()?.status
        guard status == nil || status == .disconnected || status == .invalid else {
          throw ControlError("vpn_running", "Stop VPN and wait for disconnection first")
        }
        try await BlockingIO.run {
          let items = try FileManager.default.contentsOfDirectory(
            at: FilePath.workingDirectory, includingPropertiesForKeys: nil)
          for item in items { try FileManager.default.removeItem(at: item) }
        }
        _ = await reports("crash")
        _ = await reports("oom")
        _ = await reports("power")
        return ["destroyed": true]
      }
      register(
        "profiles_parse_link",
        "Parse an import link/QR text into name and URL; pass them to profiles_create to import without camera UI.",
        ["link": Self.field("string")], required: ["link"]
      ) { p in
        var error: NSError?
        let parsed = LibboxParseRemoteProfileImportLink((p["link"] as! String), &error)
        if let error { throw error }
        guard let parsed else { throw ControlError("invalid_params", "Invalid import link") }
        return ["name": parsed.name, "url": parsed.url]
      }
    }
  }
#endif
