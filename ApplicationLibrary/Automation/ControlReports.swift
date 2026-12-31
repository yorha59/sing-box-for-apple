#if os(iOS)
  import Foundation
  import Library

  extension ControlRouter {
    struct ReportEntry {
      let id: String
      let date: Date
      let url: URL
      let read: Bool
      let kind: String
    }

    func reports(_ kind: String) async -> [ReportEntry] {
      switch kind {
      case "crash":
        await environments.crashReportManager.refresh()
        return environments.crashReportManager.reports.map {
          ReportEntry(
            id: $0.id, date: $0.date, url: $0.fileURL, read: $0.isRead, kind: $0.kind ?? "crash")
        }
      case "oom":
        await environments.oomReportManager.refresh()
        return environments.oomReportManager.reports.map {
          ReportEntry(id: $0.id, date: $0.date, url: $0.fileURL, read: $0.isRead, kind: "oom")
        }
      default:
        await environments.powerReportManager.refresh()
        return environments.powerReportManager.reports.map {
          ReportEntry(id: $0.id, date: $0.date, url: $0.fileURL, read: $0.isRead, kind: "power")
        }
      }
    }

    func reportFiles(_ report: ReportEntry) throws -> [URL] {
      let root = report.url.resolvingSymlinksInPath()
      return try FileManager.default.contentsOfDirectory(
        at: report.url, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
      ).filter {
        let values = try? $0.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        return values?.isRegularFile == true && values?.isSymbolicLink != true
          && $0.resolvingSymlinksInPath().deletingLastPathComponent() == root
      }
    }

    func registerReports() {
      let kind = Self.field("string", values: ["crash", "oom", "power"])
      let id = Self.field("string", "Exact report id returned by reports_list")
      register(
        "reports_list", "List crash/hang, memory-pressure or power reports and downloadable files.",
        ["kind": kind], required: ["kind"]
      ) { [self] p in
        let entries = await reports((p["kind"] as! String))
        return [
          "count": entries.count,
          "reports": try entries.map { r -> [String: Any] in
            [
              "id": r.id, "date": ISO8601DateFormatter().string(from: r.date), "read": r.read,
              "kind": r.kind,
              "files": try reportFiles(r).map { f -> [String: Any] in
                [
                  "name": f.lastPathComponent,
                  "bytes": (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0,
                ]
              },
            ]
          },
        ]
      }
      register(
        "reports_read",
        "Read a report file in base64 chunks (max 256 KiB). Logs/config may contain secrets. Use offset until eof.",
        [
          "kind": kind, "id": id, "file": Self.field("string"), "offset": Self.field("integer"),
          "length": Self.field("integer"),
        ], required: ["kind", "id", "file"]
      ) { [self] p in
        guard
          let report = await reports((p["kind"] as! String)).first(where: {
            $0.id == (p["id"] as! String)
          }),
          let file = try reportFiles(report).first(where: {
            $0.lastPathComponent == (p["file"] as! String)
          })
        else { throw ControlError("not_found", "Report or file not found") }
        let offset = p["offset"] as? Int ?? 0
        let length = p["length"] as? Int ?? 131072
        guard offset >= 0, (1...262144).contains(length) else {
          throw ControlError("invalid_params", "Invalid offset or length")
        }
        return try await BlockingIO.run {
          let handle = try FileHandle(forReadingFrom: file)
          defer { try? handle.close() }
          let size = try handle.seekToEnd()
          guard UInt64(offset) <= size else {
            throw ControlError("invalid_params", "Offset past end")
          }
          try handle.seek(toOffset: UInt64(offset))
          let data = try handle.read(upToCount: length) ?? Data()
          return [
            "base64": data.base64EncodedString(), "offset": offset,
            "nextOffset": offset + data.count, "totalBytes": size,
            "eof": UInt64(offset + data.count) >= size,
          ] as [String: Any]
        }
      }
      register(
        "reports_mark_read", "Mark one report as read.", ["kind": kind, "id": id],
        required: ["kind", "id"], readOnly: false
      ) { [self] p in
        let kind = (p["kind"] as! String)
        let id = (p["id"] as! String)
        guard await reports(kind).contains(where: { $0.id == id }) else {
          throw ControlError("not_found", "Report not found")
        }
        switch kind {
        case "crash":
          if let r = environments.crashReportManager.reports.first(where: { $0.id == id }) {
            environments.crashReportManager.markAsRead(r)
          }
        case "oom":
          if let r = environments.oomReportManager.reports.first(where: { $0.id == id }) {
            environments.oomReportManager.markAsRead(r)
          }
        default:
          if let r = environments.powerReportManager.reports.first(where: { $0.id == id }) {
            environments.powerReportManager.markAsRead(r)
          }
        }
        return ["markedRead": id]
      }
      register(
        "reports_delete",
        "Delete exactly the listed report ids. Export first. New reports not in ids are preserved.",
        ["kind": kind, "ids": ["type": "array", "items": ["type": "string"], "minItems": 1]],
        required: ["kind", "ids"], readOnly: false, destructive: true
      ) { [self] p in
        guard let ids = p["ids"] as? [String], !ids.isEmpty else {
          throw ControlError("invalid_params", "ids must be a nonempty string array")
        }
        let kind = (p["kind"] as! String)
        let snapshot = await reports(kind)
        guard Set(ids).isSubset(of: Set(snapshot.map(\.id))) else {
          throw ControlError("not_found", "Some report ids no longer exist; list again")
        }
        for entry in snapshot where ids.contains(entry.id) {
          try await BlockingIO.run { try FileManager.default.removeItem(at: entry.url) }
        }
        let remaining = await reports(kind)
        return ["deleted": ids, "remaining": remaining.count]
      }
    }
  }
#endif
