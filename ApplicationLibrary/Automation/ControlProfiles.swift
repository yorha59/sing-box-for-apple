#if os(iOS)
  import Foundation
  import Library
  import Libbox

  extension ControlRouter {
    func profile(_ params: [String: Any]) async throws -> Profile {
      guard let id = params["id"] as? Int64, let profile = try await ProfileManager.get(id) else {
        throw ControlError("not_found", "Profile not found")
      }
      return profile
    }

    func profileInfo(_ p: Profile) -> [String: Any] {
      [
        "id": p.mustID, "name": p.name, "type": p.type.rawValue, "order": p.order,
        "remoteURL": p.remoteURL as Any? ?? NSNull(), "autoUpdate": p.autoUpdate,
        "autoUpdateInterval": p.autoUpdateInterval,
        "lastUpdated": p.lastUpdated?.timeIntervalSince1970 as Any? ?? NSNull(),
      ]
    }

    func validateConfig(_ content: String) async throws {
      try await BlockingIO.run {
        var error: NSError?
        LibboxCheckConfig(content, &error)
        if let error { throw error }
      }
    }

    func registerProfiles() {
      let id = Self.field("integer", "Profile id from profiles_list")
      register(
        "profiles_list",
        "List stored profiles/subscriptions and selected id. Contains private subscription URLs."
      ) { [self] _ in
        [
          "selectedID": await SharedPreferences.selectedProfileID.get(),
          "profiles": try await ProfileManager.list().map(profileInfo),
        ]
      }
      register(
        "profiles_read",
        "Read the configuration JSON and metadata for editing/export. May contain secrets.",
        ["id": id], required: ["id"]
      ) { [self] p in
        let profile = try await profile(p)
        return ["profile": profileInfo(profile), "content": try await profile.readAsync()]
      }
      register(
        "profiles_create",
        "Create a local, remote subscription or iCloud profile. Pass file contents directly instead of a file picker. Validates config before saving.",
        [
          "name": Self.field("string"),
          "type": Self.field("string", values: ["local", "remote", "icloud"]),
          "content": Self.field("string"), "url": Self.field("string"),
          "path": Self.field("string", "Relative iCloud config path"),
          "autoUpdate": Self.field("boolean"),
          "interval": Self.field("integer", "Minutes, minimum 15"),
        ], required: ["name", "type"], readOnly: false
      ) { [self] p in
        let name = (p["name"] as! String)
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          throw ControlError("invalid_params", "Empty profile name")
        }
        let type = (p["type"] as! String)
        let interval = p["interval"] as? Int ?? 60
        guard (15...525600).contains(interval) else {
          throw ControlError("invalid_params", "Interval must be 15...525600 minutes")
        }
        var content = p["content"] as? String ?? "{}"
        var remoteURL: String?
        if type == "remote" {
          guard let url = p["url"] as? String, let parsed = URL(string: url),
            ["http", "https"].contains(parsed.scheme?.lowercased() ?? ""), parsed.host != nil
          else {
            throw ControlError("invalid_params", "A valid HTTP(S) subscription URL is required")
          }
          remoteURL = url
          content = try await HTTPClient.getStringAsync(url)
        }
        var existingFile = false
        let path: String
        let destination: URL
        if type == "icloud" {
          guard let supplied = p["path"] as? String, !supplied.isEmpty, !supplied.hasPrefix("/"),
            !supplied.split(separator: "/").contains("..")
          else { throw ControlError("invalid_params", "Provide a relative iCloud path") }
          guard FilePath.iCloudDirectory.isFileURL else {
            throw ControlError("unavailable", "iCloud container unavailable")
          }
          path = supplied
          destination = FilePath.iCloudDirectory.appendingPathComponent(path)
          let root = FilePath.iCloudDirectory.resolvingSymlinksInPath()
          guard destination.resolvingSymlinksInPath().path.hasPrefix(root.path + "/") else {
            throw ControlError("invalid_params", "Path escapes iCloud container")
          }
          existingFile = FileManager.default.fileExists(atPath: destination.path)
          if existingFile {
            guard p["content"] == nil else {
              throw ControlError(
                "conflict", "Existing iCloud file: omit content to import it without overwriting")
            }
            content = try await BlockingIO.run {
              try String(contentsOf: destination, encoding: .utf8)
            }
          }
        } else {
          path = "configs/\(UUID().uuidString).json"
          destination = FilePath.sharedDirectory.appendingPathComponent(path)
        }
        try await validateConfig(content)
        let savedContent = content
        if !existingFile {
          try await BlockingIO.run {
            try FileManager.default.createDirectory(
              at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try savedContent.write(to: destination, atomically: true, encoding: .utf8)
          }
        }
        let profile = Profile(
          name: try await ProfileManager.uniqueName(name),
          type: type == "remote" ? .remote : type == "icloud" ? .icloud : .local, path: path,
          remoteURL: remoteURL, autoUpdate: p["autoUpdate"] as? Bool ?? (type == "remote"),
          autoUpdateInterval: Int32(interval), lastUpdated: type == "remote" ? Date() : nil)
        do { try await ProfileManager.create(profile) } catch {
          if !existingFile { try? FileManager.default.removeItem(at: destination) }
          throw error
        }
        try await ProfileUpdateTask.configure()
        environments.profileUpdate.send()
        return profileInfo(profile)
      }
      register(
        "profiles_write",
        "Validate and save configuration content. Reloads it if active. Use expectedContent to avoid overwriting concurrent edits.",
        ["id": id, "content": Self.field("string"), "expectedContent": Self.field("string")],
        required: ["id", "content", "expectedContent"], readOnly: false
      ) { [self] p in
        let profile = try await profile(p)
        guard try await profile.readAsync() == (p["expectedContent"] as! String) else {
          throw ControlError("conflict", "Configuration changed; read it again")
        }
        let content = (p["content"] as! String)
        try await validateConfig(content)
        try await profile.writeAsync(content)
        try await profile.onProfileUpdated()
        environments.profileUpdate.send()
        return ["saved": true, "id": profile.mustID]
      }
      register(
        "profiles_edit", "Change name, subscription URL, auto-update interval and order.",
        [
          "id": id, "name": Self.field("string"), "url": Self.field("string"),
          "autoUpdate": Self.field("boolean"), "interval": Self.field("integer"),
          "order": Self.field("integer"),
        ], required: ["id"], readOnly: false
      ) { [self] p in
        let profile = try await profile(p)
        if let name = p["name"] as? String {
          guard !name.isEmpty else { throw ControlError("invalid_params", "Empty name") }
          profile.name = name
        }
        if let url = p["url"] as? String {
          guard profile.type == .remote, let parsed = URL(string: url),
            ["http", "https"].contains(parsed.scheme ?? ""), parsed.host != nil
          else {
            throw ControlError("invalid_params", "URL requires a remote profile and HTTP(S) URL")
          }
          profile.remoteURL = url
        }
        if let interval = p["interval"] as? Int {
          guard (15...525600).contains(interval) else {
            throw ControlError("invalid_params", "Invalid interval")
          }
          profile.autoUpdateInterval = Int32(interval)
        }
        if let auto = p["autoUpdate"] as? Bool { profile.autoUpdate = auto }
        if let order = p["order"] as? Int {
          guard (0...100000).contains(order) else {
            throw ControlError("invalid_params", "Invalid order")
          }
          profile.order = UInt32(order)
        }
        try await ProfileManager.update(profile)
        try await ProfileUpdateTask.configure()
        environments.profileUpdate.send()
        return profileInfo(profile)
      }
      register(
        "profiles_select", "Select a stored profile, reloading the running local VPN if needed.",
        ["id": id], required: ["id"], readOnly: false
      ) { [self] p in
        let profile = try await profile(p)
        await SharedPreferences.selectedProfileID.set(profile.mustID)
        environments.selectedProfileUpdate.send()
        try await profile.onProfileUpdated()
        return ["selectedID": profile.mustID]
      }
      register(
        "profiles_refresh", "Fetch and validate a remote subscription, then reload if active.",
        ["id": id], required: ["id"], readOnly: false
      ) { [self] p in
        let profile = try await profile(p)
        guard profile.type == .remote else {
          throw ControlError("invalid_params", "Not a remote subscription")
        }
        try await profile.updateRemoteProfile()
        environments.profileUpdate.send()
        return profileInfo(profile)
      }
      register(
        "profiles_delete",
        "Delete an inactive profile record (same behavior as app). Select another profile before deleting the selected one.",
        ["id": id], required: ["id"], readOnly: false, destructive: true
      ) { [self] p in
        let profile = try await profile(p)
        guard await SharedPreferences.selectedProfileID.get() != profile.mustID else {
          throw ControlError("conflict", "Select another profile first")
        }
        try await ProfileManager.delete(profile)
        environments.profileUpdate.send()
        return ["deletedID": profile.mustID]
      }
      register(
        "profiles_share",
        "Return remote import link/QR payload; local profiles return JSON content instead of opening the share sheet.",
        ["id": id], required: ["id"]
      ) { [self] p in
        let profile = try await profile(p)
        if profile.type == .remote {
          return ["name": profile.name, "url": profile.shareLink.absoluteString]
        }
        return ["name": profile.name, "content": try await profile.readAsync()]
      }
      register(
        "profiles_export_bpf", "Export a profile as a .bpf payload for file or QR transfer.",
        ["id": id], required: ["id"]
      ) { [self] p in
        let profile = try await profile(p)
        return [
          "name": profile.name + ".bpf",
          "base64": try await profile.encodedContentDataAsync().base64EncodedString(),
        ]
      }
      register(
        "profiles_import_bpf",
        "Import a staged .bpf file without changing the selected profile. Upload it with files_upload first.",
        ["handle": Self.field("string")], required: ["handle"], readOnly: false
      ) { [self] p in
        let file = try uploaded(p["handle"] as! String)
        let data = try await BlockingIO.run { try Data(contentsOf: file) }
        let content = try LibboxProfileContent.from(data)
        guard [LibboxProfileTypeLocal, LibboxProfileTypeRemote].contains(content.type) else {
          throw ControlError("invalid_params", "Unsupported profile type")
        }
        var values: [String: Any] = [
          "name": content.name,
          "type": content.type == LibboxProfileTypeRemote ? "remote" : "local",
          "content": content.config,
        ]
        if content.type == LibboxProfileTypeRemote {
          values["url"] = content.remotePath
          values["autoUpdate"] = content.autoUpdate
          values["interval"] = max(15, Int(content.autoUpdateInterval))
        }
        return try await call("profiles_create", values)
      }
      register(
        "config_check", "Validate configuration using the same core as the editor.",
        ["content": Self.field("string")], required: ["content"]
      ) { [self] p in
        try await validateConfig((p["content"] as! String))
        return ["valid": true]
      }
      register(
        "config_format", "Format configuration using the same core as the editor; does not save.",
        ["content": Self.field("string")], required: ["content"]
      ) { p in
        try await BlockingIO.run {
          var error: NSError?
          let formatted = LibboxFormatConfig((p["content"] as! String), &error)
          if let error { throw error }
          return ["content": formatted?.value ?? ""]
        }
      }
    }
  }
#endif
