#if os(iOS)
  import Foundation
  import Library
  import Libbox

  extension ControlRouter {
    func uploaded(_ id: String) throws -> URL {
      guard let file = files[id] else { throw ControlError("not_found", "File handle not found") }
      return file
    }

    func registerFiles() {
      register(
        "files_upload",
        "Stage a file without a picker. First call: name+base64+offset=0. Append using returned handle and exact nextOffset. Max 1 MiB/chunk, 64 MiB/file; staging clears when app backgrounds.",
        [
          "handle": Self.field("string"), "name": Self.field("string"),
          "base64": Self.field("string"), "offset": Self.field("integer"),
        ], required: ["base64", "offset"], readOnly: false
      ) { [self] p in
        guard let data = Data(base64Encoded: (p["base64"] as! String)), data.count <= 1_048_576,
          let offset = p["offset"] as? Int, offset >= 0, offset + data.count <= 67_108_864
        else { throw ControlError("invalid_params", "Invalid chunk or file exceeds 64 MiB") }
        let id: String
        let file: URL
        if let handle = p["handle"] as? String {
          id = handle
          file = try uploaded(id)
        } else {
          guard files.count < 8, offset == 0, let name = p["name"] as? String, !name.isEmpty,
            name == (name as NSString).lastPathComponent, name != ".", name != ".."
          else {
            throw ControlError(
              "invalid_params", "Provide a basename and offset=0; at most 8 staged files")
          }
          id = UUID().uuidString
          file = fileRoot.appendingPathComponent(id).appendingPathComponent(name)
          try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
          guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
            throw ControlError("write_failed", "Cannot create staging file")
          }
          files[id] = file
        }
        try await BlockingIO.run {
          let handle = try FileHandle(forWritingTo: file)
          defer { try? handle.close() }
          guard try handle.seekToEnd() == UInt64(offset) else {
            throw ControlError("conflict", "Offset mismatch; do not retry chunks blindly")
          }
          try handle.write(contentsOf: data)
        }
        return ["handle": id, "nextOffset": offset + data.count]
      }
      register(
        "files_read", "Download a staged/exported file in base64 chunks.",
        ["handle": Self.field("string"), "offset": Self.field("integer")], required: ["handle"]
      ) { [self] p in
        let file = try uploaded((p["handle"] as! String))
        let offset = p["offset"] as? Int ?? 0
        guard offset >= 0 else { throw ControlError("invalid_params", "Negative offset") }
        return try await BlockingIO.run {
          let h = try FileHandle(forReadingFrom: file)
          defer { try? h.close() }
          let size = try h.seekToEnd()
          guard UInt64(offset) <= size else {
            throw ControlError("invalid_params", "Offset past end")
          }
          try h.seek(toOffset: UInt64(offset))
          let data = try h.read(upToCount: 262144) ?? Data()
          return [
            "name": file.lastPathComponent, "base64": data.base64EncodedString(),
            "nextOffset": offset + data.count, "totalBytes": size,
            "eof": UInt64(offset + data.count) >= size,
          ] as [String: Any]
        }
      }
      register(
        "files_delete", "Delete a staged temporary file by opaque handle.",
        ["handle": Self.field("string")], required: ["handle"], readOnly: false, destructive: true
      ) { [self] p in
        let id = (p["handle"] as! String)
        let file = try uploaded(id)
        try FileManager.default.removeItem(at: file)
        files.removeValue(forKey: id)
        return ["deleted": id]
      }
      register("fonts_list", "List imported terminal fonts.") { _ in
        await ImportedFontStore.shared.bootstrap()
        return ImportedFontStore.shared.fonts.map {
          ["name": $0.fileURL.lastPathComponent, "family": $0.familyName]
        }
      }
      register(
        "fonts_import", "Import a staged font file into the terminal font picker.",
        ["handle": Self.field("string")], required: ["handle"], readOnly: false
      ) { [self] p in
        try await ImportedFontStore.shared.importFile(from: uploaded((p["handle"] as! String)))
        return ["imported": true]
      }
      register(
        "fonts_delete", "Remove an imported font by the exact filename returned by fonts_list.",
        ["name": Self.field("string")], required: ["name"], readOnly: false, destructive: true
      ) { p in
        await ImportedFontStore.shared.bootstrap()
        guard
          let font = ImportedFontStore.shared.fonts.first(where: {
            $0.fileURL.lastPathComponent == (p["name"] as! String)
          })
        else { throw ControlError("not_found", "Font not found") }
        try await ImportedFontStore.shared.delete(font)
        return ["deleted": true]
      }
      register(
        "taildrop_list",
        "Read received/in-progress Taildrop files for an endpoint; opens the inbox and marks it read like the page.",
        ["endpoint": Self.field("string")], required: ["endpoint"], readOnly: false
      ) { [self] p in
        try await coreReady()
        let endpoint = (p["endpoint"] as! String)
        if inboxEndpoints.insert(endpoint).inserted { inbox.open(endpointTag: endpoint) }
        return Self.snapshot(inbox.inbox(endpointTag: endpoint))
      }
      register(
        "taildrop_delete", "Delete a received Taildrop file.",
        ["endpoint": Self.field("string"), "name": Self.field("string")],
        required: ["endpoint", "name"], readOnly: false, destructive: true
      ) { [self] p in
        try await core {
          try $0.deleteTaildropFile((p["endpoint"] as! String), name: (p["name"] as! String))
        }
      }
      register(
        "taildrop_cancel_receiving", "Cancel an incoming Taildrop transfer.",
        [
          "endpoint": Self.field("string"), "name": Self.field("string"),
          "senderID": Self.field("string"),
        ], required: ["endpoint", "name", "senderID"], readOnly: false
      ) { [self] p in
        try await core {
          try $0.cancelTaildropReceiving(
            (p["endpoint"] as! String), senderID: (p["senderID"] as! String),
            name: (p["name"] as! String))
        }
      }
      register(
        "taildrop_send",
        "Send staged files to a specified Tailscale peer; poll taildrop_sending. This transmits file contents to that peer.",
        [
          "endpoint": Self.field("string"), "peerID": Self.field("string"),
          "handles": ["type": "array", "items": ["type": "string"]],
        ], required: ["endpoint", "peerID", "handles"], readOnly: false
      ) { [self] p in
        try await coreReady()
        guard let handles = p["handles"] as? [String], !handles.isEmpty else {
          throw ControlError("invalid_params", "Provide file handles")
        }
        let urls = try handles.map(uploaded)
        try await sender.start(
          endpointTag: (p["endpoint"] as! String), peerStableID: (p["peerID"] as! String),
          peerName: (p["peerID"] as! String), urls: urls)
        return ["accepted": true]
      }
      register(
        "taildrop_sending", "List send progress and errors, or cancel one transfer.",
        ["cancelID": Self.field("string")], readOnly: false
      ) { [self] p in
        if let id = p["cancelID"] as? String {
          guard let uuid = UUID(uuidString: id),
            sender.sendingSessions.contains(where: { $0.id == uuid })
          else { throw ControlError("not_found", "Transfer not found") }
          sender.cancel(sessionID: uuid)
        }
        return sender.sendingSessions.map { s -> [String: Any] in
          [
            "id": s.id.uuidString, "endpoint": s.endpointTag, "peer": s.peerName,
            "finished": s.finished, "error": s.errorMessage as Any? ?? NSNull(),
            "files": s.files.map {
              ["name": $0.name, "size": $0.size, "sent": $0.sentBytes, "completed": $0.completed]
                as [String: Any]
            },
          ]
        }
      }
      register(
        "taildrop_download",
        "Start exporting a received file into staging; poll jobs_status for a handle, then files_read.",
        ["endpoint": Self.field("string"), "name": Self.field("string")],
        required: ["endpoint", "name"], readOnly: false
      ) { [self] p in
        try await coreReady()
        guard jobs.count < 8, files.count < 8 else {
          throw ControlError("limit", "Release completed jobs/files first")
        }
        let id = UUID().uuidString
        let job = ControlJob()
        jobs[id] = job
        job.task = Task { [weak self] in
          do {
            let file = try await TaildropInboxViewModel.downloadToTemporaryDirectory(
              endpointTag: (p["endpoint"] as! String), name: (p["name"] as! String),
              onProgress: { _ in })
            guard let self, !Task.isCancelled else {
              await TaildropInboxViewModel.removeTemporaryFile(file)
              return
            }
            let handle = UUID().uuidString
            self.files[handle] = file
            job.result = ["handle": handle]
          } catch { job.error = error.localizedDescription }
          job.finished = true
        }
        return ["job": id]
      }
      register(
        "jobs_status", "Read an asynchronous export job, optionally cancel/release it.",
        [
          "id": Self.field("string"), "cancel": Self.field("boolean"),
          "release": Self.field("boolean"),
        ], required: ["id"], readOnly: false
      ) { [self] p in
        let id = (p["id"] as! String)
        guard let job = jobs[id] else { throw ControlError("not_found", "Job not found") }
        if p["cancel"] as? Bool == true { job.task?.cancel() }
        let result: [String: Any] = [
          "finished": job.finished, "result": job.result, "error": job.error,
        ]
        if p["release"] as? Bool == true {
          guard job.finished else {
            throw ControlError("busy", "Cancel or wait for job before releasing")
          }
          jobs.removeValue(forKey: id)
        }
        return result
      }
    }
  }

  @MainActor
  final class ControlJob {
    var task: Task<Void, Never>?
    var finished = false
    var result: [String: Any] = [:]
    var error = ""
  }
#endif
