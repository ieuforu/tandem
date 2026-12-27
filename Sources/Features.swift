import Foundation
#if !WORKSPACE_TEST
import AppKit
import Combine

struct WindowLimit: Identifiable, Sendable {
  let minutes: Int, used: Int
  var reset: Date?
  var id: Int { minutes }
  var label: String {
    minutes == 10080 ? "每周额度" : minutes % 60 == 0 ? "\(minutes/60) 小时" : "\(minutes) 分钟"
  }
  static func read(_ json: JSON, durations: [String: Int] = [:]) -> [Self] {
    ["primary", "secondary"].compactMap { key in
      let v = json.obj(key)
      guard let n = v["windowDurationMins"] as? Int ?? durations[key], n > 0,
        let u = v["usedPercent"] as? Int, (0...100).contains(u)
      else {
        return nil
      }
      return Self(
        minutes: n, used: u,
        reset: (v["resetsAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) })
    }
  }
}
struct Week: Sendable {
  var days = [Date: Int]()
  var input = 0, cached = 0, output = 0, skipped = 0
  var sessions = Set<String>()
  var total: Int { input + output }
}
#endif

struct SavedChat: Codable {
  var engine: String, id: String, title: String, path: String, draft: String, images: [Data],
    active: Bool
  var draftUTF8: Data?

  var restoredDraft: String {
    // Keep a leading U+FEFF when validating the original source.
    guard let draftUTF8, let raw = String(validating: draftUTF8, as: UTF8.self),
      raw == draft else { return draft }
    return raw
  }

  // Binary encoders can intern canonically equal strings across tabs.
  // Only ambiguous drafts need extra bytes. Keep the old string for
  // existing readers and leave all unambiguous rows unchanged.
  static func encoded(_ rows: [Self]) throws -> Data {
    struct Written: Decodable { let draft: String }
    let encoder = PropertyListEncoder()
    let data = try encoder.encode(rows)
    guard rows.contains(where: { !$0.draft.isEmpty }) else { return data }
    // A canonical match must share the same suffix of whole characters.
    // Only read back the draft fields if a match is possible.
    var seen = Set<Substring>(), shared = Set<Substring>()
    for row in rows {
      for text in [row.id, row.title, row.engine, row.path, row.draft] where !text.isEmpty {
        let key = text.suffix(8)
        if !seen.insert(key).inserted { shared.insert(key) }
      }
    }
    guard rows.contains(where: { shared.contains($0.draft.suffix(8)) }) else { return data }
    let written = try PropertyListDecoder().decode([Written].self, from: data)
    var ambiguous = Set<String>()
    for (row, saved) in zip(rows, written) where !SourceText.identical(row.draft, saved.draft) {
      ambiguous.insert(row.draft)
    }
    guard !ambiguous.isEmpty else { return data }
    var output = rows
    for i in rows.indices where ambiguous.contains(rows[i].draft) {
      output[i].draftUTF8 = Data(rows[i].draft.utf8)
    }
    return try encoder.encode(output)
  }
}

// A failed restore is not an empty workspace. Keep the original untouched
// on an immediate quit, and preserve it once before the first replacement.
struct WorkspaceFile {
  let url: URL
  private(set) var needsBackup = false

  init(_ url: URL) { self.url = url }

  mutating func read() -> [SavedChat] {
    needsBackup = false
    do {
      let bytes = try Data(contentsOf: url)
      return try PropertyListDecoder().decode([SavedChat].self, from: bytes)
    } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
      return []
    } catch {
      needsBackup = true
      return []
    }
  }

  mutating func write(_ rows: [SavedChat]) throws {
    if needsBackup && rows.isEmpty { return }
    let bytes = try SavedChat.encoded(rows)
    let fs = FileManager.default
    try fs.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    if needsBackup {
      // The user may already have moved the damaged file aside in Finder.
      let attrs: [FileAttributeKey: Any]?
      do { attrs = try fs.attributesOfItem(atPath: url.path) }
      catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile { attrs = nil }
      if let attrs {
        guard attrs[.type] as? FileAttributeType == .typeRegular else { throw CocoaError(.fileReadUnknown) }
        let backup = url.deletingPathExtension().appendingPathExtension("recovery-\(UUID().uuidString).plist")
        try fs.copyItem(at: url, to: backup)
        try fs.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
      }
      needsBackup = false
    }
    try bytes.write(to: url, options: .atomic)
    try fs.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
  }
}

#if !WORKSPACE_TEST
extension Model {
  func register(_ c: Chat) {
    c.workspace = self
    c.readingStore = readingStore
    if c.codex { c.meter = meter }
    tabs.append(c)
    c.changed = { [weak self, weak c] message in
      guard let self, let c else { return }
      if self.chat !== c || !self.workspaceIsFront {
        self.alerts[c.id] = message
        NSApp.dockTile.badgeLabel = String(self.alerts.count)
        NSApp.requestUserAttention(.informationalRequest)
      }
      self.scheduleSave()
    }
    watchers[c.id] = c.$draft.removeDuplicates(by: SourceText.identical).map { _ in () }.merge(
      with: c.$photos.map { _ in () }, c.$sessionID.map { _ in () }, c.$title.map { _ in () }
    ).sink { [weak self] _ in self?.scheduleSave() }
  }
  func scheduleSave() {
    pendingSave?.cancel()
    pendingSave = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(450))
      if !Task.isCancelled { self?.save() }
    }
  }
  @discardableResult func save() -> Bool {
    pendingSave?.cancel()
    pendingSave = nil
    readingStore.flush()
    do {
      let rows = tabs.filter {
        !$0.codex || $0 === chat || $0.running || !$0.draft.isEmpty || !$0.photos.isEmpty ||
          $0.sessionID.isEmpty || alerts[$0.id] != nil
      }.map { c in
        let draft = c.workspaceDraft
        return SavedChat(
          engine: c.engine.rawValue, id: c.sessionID, title: c.title, path: c.cwd,
          draft: draft.text, images: draft.photos.map(\.data), active: c === chat)
      }
      try workspaceFile.write(rows)
      saveError = false
      return true
    } catch {
      saveError = true
      return false
    }
  }
  func restore() {
    let rows = workspaceFile.read()
    var active: Chat?
    for row in rows {
      guard let e = Engine(rawValue: row.engine) else { continue }
      let c = Chat(e, Session(id: row.id, title: row.title, cwd: row.path, updated: nil), row.path)
      c.draft = row.restoredDraft
      c.photos = row.images.map { Attachment(data: $0) }
      register(c)
      if row.active { active = c }
    }
    if let active { focus(active) }
  }
  func focus(_ c: Chat) {
    if selected != c.engine { selected = c.engine }
    if chat !== c { chat = c }
    clearAlert(c)
    scheduleSave()
    if !c.opened {
      c.opened = true
      Task { await c.open() }
    } else {
      c.reconcile()
    }
  }
  func clearAlert(_ c: Chat) {
    if chat === c && workspaceIsFront { didReadChat.send(c) }
    guard alerts[c.id] != nil else { return }
    alerts[c.id] = nil
    NSApp.dockTile.badgeLabel = alerts.isEmpty ? nil : String(alerts.count)
  }
  func dismiss(_ c: Chat) {
    guard !c.running else { return }
    if !c.draft.isEmpty || !c.photos.isEmpty {
      let alert = NSAlert()
      alert.messageText = "关闭会话并丢弃草稿？"
      alert.addButton(withTitle: "取消")
      alert.addButton(withTitle: "丢弃")
      guard alert.runModal() == .alertSecondButtonReturn else { return }
    }
    if chat === c { chat = nil }
    clearAlert(c)
    watchers[c.id] = nil
    c.close()
    tabs.removeAll { $0 === c }
    save()
  }
}

struct HistoricUsage: Sendable {
  let used: Int?, limit: Int?, total: Int?
  static func latest(_ path: String) -> HistoricUsage? {
    let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
      .resolvingSymlinksInPath().path
    let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
    guard url.pathExtension == "jsonl",
      ["sessions", "archived_sessions"].contains(where: {
        url.path.hasPrefix(root + "/" + $0 + "/")
      }),
      let f = try? FileHandle(forReadingFrom: url)
    else { return nil }
    defer { try? f.close() }
    guard let length = try? f.seekToEnd() else { return nil }
    var end = length
    var tail = Data()
    while end > 0 {
      let begin = end > 262144 ? end - 262144 : 0
      do {
        try f.seek(toOffset: begin)
        var data = try f.read(upToCount: Int(end - begin)) ?? Data()
        data.append(tail)
        let lines = data.split(separator: 10, omittingEmptySubsequences: false)
        tail = Data((lines.first ?? Data()).prefix(8192))
        for line in lines.dropFirst(begin == 0 ? 0 : 1).reversed()
        where line.prefix(200).range(of: Data("\"token_count\"".utf8)) != nil {
          guard let row = try? JSONSerialization.jsonObject(with: line) as? JSON,
            let info = row.obj("payload")["info"] as? JSON
          else { continue }
          return HistoricUsage(
            used: info.obj("last_token_usage")["total_tokens"] as? Int,
            limit: info["model_context_window"] as? Int,
            total: info.obj("total_token_usage")["total_tokens"] as? Int)
        }
      } catch { return nil }
      end = begin
    }
    return nil
  }
}
#endif
