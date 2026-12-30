import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
#if !WORKSPACE_TEST && !USAGE_LOG_TEST && canImport(AppKit)
import AppKit
import Combine
#endif

#if !WORKSPACE_TEST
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
  var idUTF8: Data?, titleUTF8: Data?, pathUTF8: Data?

  var restoredDraft: String {
    // Keep a leading U+FEFF when validating the original source.
    guard let draftUTF8, let raw = SourceText.validUTF8(draftUTF8),
      raw == draft else { return draft }
    return raw
  }

  // A composed and a decomposed draft can compare equal as Strings.
  // Reuse the stored snapshot only when even the original bytes match.
  func matches(_ other: Self) -> Bool {
    active == other.active && SourceText.identical(id, other.id)
      && SourceText.identical(engine, other.engine) && SourceText.identical(path, other.path)
      && SourceText.identical(title, other.title) && SourceText.identical(restoredDraft, other.restoredDraft)
      && images == other.images
  }

  // The binary encoder interns canonically equal strings, including
  // between different fields and in workspaces with no drafts. Preserve
  // the original bytes only for the affected strings. Images stay binary.
  static func encoded(_ rows: [Self]) throws -> Data {
    // Compare a few whole characters at each end before hashing an
    // entire multi-megabyte draft. Equality here is still canonical.
    struct Ends: Hashable { let start, end: Substring }
    var groups = [Ends: [String]]()
    for row in rows {
      for text in [row.engine, row.id, row.title, row.path, row.restoredDraft] where !text.isEmpty {
        groups[Ends(start: text.prefix(4), end: text.suffix(4)), default: []].append(text)
      }
    }
    var ambiguous = Set<String>()
    for texts in groups.values where texts.count > 1 {
      if texts.dropFirst().allSatisfy({ SourceText.identical(texts[0], $0) }) { continue }
      var seen = Set<String>()
      for text in texts {
        let (inserted, first) = seen.insert(text)
        if !inserted && !SourceText.identical(first, text) { ambiguous.insert(text) }
      }
    }
    let encoder = PropertyListEncoder()
    guard !ambiguous.isEmpty else { return try encoder.encode(rows) }
    var output = rows
    for (i, row) in rows.enumerated() {
      if ambiguous.contains(row.id) { output[i].idUTF8 = Data(row.id.utf8) }
      if ambiguous.contains(row.title) { output[i].titleUTF8 = Data(row.title.utf8) }
      if ambiguous.contains(row.path) { output[i].pathUTF8 = Data(row.path.utf8) }
      if ambiguous.contains(row.restoredDraft) { output[i].draftUTF8 = Data(row.restoredDraft.utf8) }
    }
    return try encoder.encode(output)
  }
}

extension SavedChat {
  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    // The extra bytes can distinguish spellings but must never redirect
    // a conversation to a different path or replace an unrelated ID.
    func original(_ key: CodingKeys, _ bytes: CodingKeys) throws -> String {
      let text = try fields.decode(String.self, forKey: key)
      guard let data = try fields.decodeIfPresent(Data.self, forKey: bytes),
        let raw = SourceText.validUTF8(data), raw == text else { return text }
      return raw
    }
    self.init(engine: try fields.decode(String.self, forKey: .engine),
      id: try original(.id, .idUTF8), title: try original(.title, .titleUTF8),
      path: try original(.path, .pathUTF8), draft: try original(.draft, .draftUTF8),
      images: try fields.decode([Data].self, forKey: .images),
      active: try fields.decode(Bool.self, forKey: .active))
  }
}

// A failed restore is not an empty workspace. Keep the original untouched
// on an immediate quit, and preserve it once before the first replacement.
struct WorkspaceFile {
  struct Busy: Error {}
  let url: URL
  private(set) var needsBackup = false
  private var previous: [SavedChat]?
  private var version: Version?
  private var verifiedPeer: Version?
  // Only the newest plan may publish. Its task owns the temporary files.
  private weak var latest: Pending?

  // Atomic replacement changes the inode. A direct edit changes the
  // status timestamp, even when the size and modification date match.
  fileprivate struct Version: Equatable {
    let volume: dev_t, number: ino_t, size: off_t
    let changed: time_t, nanos: Int, isPrivate: Bool, shared: Bool
  }
  private func currentVersion() throws -> Version? {
    var info = stat()
    guard lstat(url.path, &info) == 0 else {
      if errno == ENOENT { return nil }
      throw CocoaError(.fileReadUnknown)
    }
    guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw CocoaError(.fileReadUnknown) }
    #if canImport(Darwin)
      let changed = info.st_ctimespec
    #else
      let changed = info.st_ctim
    #endif
    return Version(volume: info.st_dev, number: info.st_ino, size: info.st_size,
      changed: changed.tv_sec, nanos: changed.tv_nsec, isPrivate: info.st_mode & 0o777 == 0o600,
      shared: info.st_nlink > 1)
  }

  // Test large files before allocating the full buffer. Binary plists end
  // with a nonzero table offset. Allow encoding markers, whitespace and
  // OpenStep comments before a text plist.
  private func readRows(_ current: Version) throws -> [SavedChat]? {
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
      info.st_dev == current.volume, info.st_ino == current.number, info.st_size == current.size
    else { throw Busy() }
    if current.size >= 1 << 20 {
      var header = [UInt8](repeating: 0, count: 8)
      guard pread(fd, &header, 8, 0) == 8 else { throw CocoaError(.fileReadUnknown) }
      if header.starts(with: "bplist".utf8) {
        var end: UInt64 = 0
        guard pread(fd, &end, 8, current.size - 8) == 8 else { throw CocoaError(.fileReadUnknown) }
        let table = UInt64(bigEndian: end)
        if table < 8 || table >= UInt64(current.size - 32) { return nil }
      } else {
        guard let first = header.first(where: { $0 != 0 }),
          [0xef, 0xfe, 0xff].contains(first) || (9...13).contains(first) || "<(/# ".utf8.contains(first)
        else { return nil }
      }
    }
    // Read the checked file descriptor directly. Grow-by-chunk reads
    // repeatedly copy large attachments, and reopening can follow a swap.
    var bytes = Data(count: Int(current.size))
    try bytes.withUnsafeMutableBytes { buffer in
      var offset = 0
      while offset < buffer.count {
        let count = pread(fd, buffer.baseAddress! + offset, min(buffer.count - offset, 8 << 20), off_t(offset))
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { throw CocoaError(.fileReadUnknown) }
        offset += count
      }
    }
    return try? PropertyListDecoder().decode([SavedChat].self, from: bytes)
  }

  init(_ url: URL) { self.url = url }

  mutating func read(accepts: (String) -> Bool = { _ in true }) -> [SavedChat] {
    latest = nil
    needsBackup = false
    previous = nil
    version = nil
    verifiedPeer = nil
    do {
      version = try currentVersion()
      guard let version else { previous = []; return [] }
      guard let decoded = try readRows(version) else { needsBackup = true; return [] }
      // An older app may understand only some engines in a newer file.
      // Keep the full original until the first actual edit, then back it up.
      let rows = decoded.filter { accepts($0.engine) }
      needsBackup = rows.count != decoded.count
      previous = rows
      return rows
    } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
      previous = []
      version = nil
      return []
    } catch {
      needsBackup = true
      return []
    }
  }

  // A second app may have saved since our last read. Its valid edits win
  // over an idle quit. After corruption, restore the last good in-memory
  // snapshot through the same backup-before-replacement path as an edit.
  private mutating func keepExisting(_ current: Version, rows: [SavedChat]) throws -> Bool {
    if current.isPrivate && (current == version || current == verifiedPeer) { return true }
    var same = current == version
    if !same {
      // An empty instance has no drafts to recover. Leave an unreadable
      // external file untouched until there is a real edit to save.
      guard let other = try readRows(current) else { return rows.isEmpty }
      same = other.elementsEqual(rows, by: { $0.matches($1) })
    }
    var checked = current
    if !current.isPrivate {
      // Never chmod another name for the same file. Detach only our own
      // complete snapshot by writing it privately through the usual path.
      if current.shared { return !same || needsBackup }
      let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
      guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
      defer { close(fd) }
      var info = stat()
      guard fstat(fd, &info) == 0, info.st_nlink == 1, info.st_dev == current.volume,
        info.st_ino == current.number, try currentVersion() == current else { throw Busy() }
      guard fchmod(fd, 0o600) == 0, let updated = try currentVersion(), updated.isPrivate,
        updated.number == current.number, updated.volume == current.volume
      else { throw CocoaError(.fileWriteNoPermission) }
      checked = updated
    }
    if same { version = checked } else { verifiedPeer = checked }
    return true
  }

  // Open a private file before handing work to the encoder. Cancellation
  // can unlink it immediately, even if the worker is still writing to it.
  final class Pending: Sendable {
    fileprivate let rows: [SavedChat], observed: Version?, unchanged: Bool
    fileprivate let staging: URL, next: URL
    private let output: FileHandle
    fileprivate init(_ rows: [SavedChat], in directory: URL, observed: Version?, unchanged: Bool) throws {
      self.rows = rows
      self.observed = observed
      self.unchanged = unchanged
      staging = directory.appendingPathComponent(".workspace-\(UUID().uuidString)", isDirectory: true)
      next = staging.appendingPathComponent("next")
      // Foundation may chmod after creation, leaving a brief exposure.
      guard mkdir(staging.path, 0o700) == 0 else { throw CocoaError(.fileWriteUnknown) }
      let fd = open(next.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
      guard fd >= 0 else {
        rmdir(staging.path)
        throw CocoaError(.fileWriteUnknown)
      }
      output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
    fileprivate func discard() { try? FileManager.default.removeItem(at: staging) }
    deinit { discard() }
    fileprivate func stage(cancellable: Bool = false) throws {
      let data = try SavedChat.encoded(rows)
      if cancellable { try Task.checkCancellation() }
      try output.write(contentsOf: data)
      guard fchmod(output.fileDescriptor, 0o600) == 0 else { throw CocoaError(.fileWriteNoPermission) }
      try output.synchronize()
      try output.close()
    }
    @MainActor func stageInBackground() async throws {
      let writer = Task.detached(priority: .utility) { try self.stage(cancellable: true) }
      try await withTaskCancellationHandler {
        try await writer.value
      } onCancel: {
        writer.cancel()
        self.discard()
      }
      try Task.checkCancellation()
    }
  }
  mutating func plan(_ rows: [SavedChat]) throws -> Pending? {
    latest?.discard()
    latest = nil
    if needsBackup && rows.isEmpty && previous?.isEmpty != false { return nil }
    // Repeated focus, close and quit events often have nothing to save.
    let observed = try currentVersion()
    let unchanged = previous?.elementsEqual(rows, by: { $0.matches($1) }) == true
    if unchanged, let observed, try keepExisting(observed, rows: rows) { return nil }
    let directory = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let pending = try Pending(rows, in: directory, observed: observed, unchanged: unchanged)
    latest = pending
    return pending
  }
  @discardableResult mutating func write(_ rows: [SavedChat]) throws -> URL? {
    let pending = try plan(rows)
    try pending?.stage()
    return try commit(pending)
  }
  mutating func commit(_ pending: Pending?) throws -> URL? {
    guard let pending else { return nil }
    guard pending === latest else { throw CancellationError() }
    latest = nil
    let fs = FileManager.default
    let directory = url.deletingLastPathComponent()

    // Serialize only the final check and replacement across app instances.
    // A busy peer must never block the main thread waiting for a lock.
    let lockFile = directory.appendingPathComponent(".\(url.lastPathComponent).lock")
    let lock = open(lockFile.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
    guard lock >= 0 else { throw CocoaError(.fileWriteUnknown) }
    defer { close(lock) }
    var info = stat()
    guard fstat(lock, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_nlink == 1
    else { throw CocoaError(.fileWriteUnknown) }
    guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
      if errno == EWOULDBLOCK { throw Busy() }
      throw CocoaError(.fileWriteUnknown)
    }
    let current = try currentVersion()
    if pending.unchanged && current != pending.observed { throw Busy() }
    var recovery: URL?
    if let current, needsBackup || current != version {
      let copy = pending.staging.appendingPathComponent("previous")
      try fs.copyItem(at: url, to: copy)
      try fs.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
      let backup = url.deletingPathExtension().appendingPathExtension("recovery-\(UUID().uuidString).plist")
      try fs.moveItem(at: copy, to: backup)
      recovery = backup
    }
    guard try currentVersion() == current, rename(pending.next.path, url.path) == 0 else {
      throw CocoaError(.fileWriteUnknown)
    }
    previous = pending.rows
    version = try? currentVersion()
    verifiedPeer = nil
    needsBackup = false
    return recovery
  }
}

#if canImport(AppKit)
extension SourceText {
  // AppKit can publish two distinct UTF-16 snapshots for an IME edit of
  // unchanged length. Compare the original code units without making
  // UTF-8 copies. Most edits touch the end, but also check the beginning
  // early when an unsent prompt is restored ahead of a long draft.
  static func identicalDraft(_ left: String, _ right: String) -> Bool {
    if left.isContiguousUTF8 && right.isContiguousUTF8 { return identical(left, right) }
    let lhs = left as NSString, rhs = right as NSString
    if lhs === rhs { return true }
    let length = lhs.length
    guard length == rhs.length else { return false }
    let capacity = 1024
    guard length > capacity, !left.isContiguousUTF8, !right.isContiguousUTF8 else {
      return lhs.isEqual(to: right)
    }
    return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: 2 * capacity) { buffer in
      let a = buffer.baseAddress!, b = a + capacity
      var start = 0, end = length, fromEnd = true
      while start < end {
        let count = min(capacity, end - start)
        let range = NSRange(location: fromEnd ? end - count : start, length: count)
        lhs.getCharacters(a, range: range)
        rhs.getCharacters(b, range: range)
        if memcmp(a, b, count * MemoryLayout<UInt16>.stride) != 0 { return false }
        if fromEnd { end -= count } else { start += count }
        fromEnd.toggle()
      }
      return true
    }
  }
}
#endif

#if !WORKSPACE_TEST && !USAGE_LOG_TEST && canImport(AppKit)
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
    watchers[c.id] = c.$draft.removeDuplicates(by: SourceText.identicalDraft).map { _ in () }.merge(
      with: c.$photos.map { _ in () }, c.$sessionID.map { _ in () }, c.$title.map { _ in () }
    ).sink { [weak self] _ in self?.scheduleSave() }
  }
  func scheduleSave() { scheduleSave(retries: 1) }
  private func scheduleSave(retries: Int) {
    pendingSave?.cancel()
    pendingSave = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
      guard !Task.isCancelled, let self else { return }
      let ready: Result<WorkspaceFile.Pending?, Error>
      do {
        let rows = self.snapshot()
        let pending = try self.workspaceFile.plan(rows)
        try await pending?.stageInBackground()
        ready = .success(pending)
      } catch { ready = .failure(error) }
      // New edits and manual saves cancel older snapshots before publication.
      guard !Task.isCancelled else { return }
      self.pendingSave = nil
      _ = self.persist(retries: retries) { try self.workspaceFile.commit(ready.get()) }
    }
  }
  @discardableResult func save() -> Bool {
    pendingSave?.cancel()
    pendingSave = nil
    // Closing the window or quitting requires immediate confirmation.
    let rows = snapshot()
    return persist(retries: 0) { try workspaceFile.write(rows) }
  }
  private func snapshot() -> [SavedChat] {
    readingStore.flush()
    return tabs.filter {
      !$0.codex || $0 === chat || $0.running || $0.hasDraft ||
        $0.sessionID.isEmpty || alerts[$0.id] != nil
    }.map { c in
      let draft = c.workspaceDraft
      return SavedChat(
        engine: c.engine.rawValue, id: c.sessionID, title: c.title, path: c.cwd,
        draft: draft.text, images: draft.photos.map(\.data), active: c === chat)
    }
  }
  private func persist(retries: Int, _ publish: () throws -> URL?) -> Bool {
    do {
      if let recovery = try publish() { workspaceRecovery = recovery }
      if saveError { saveError = false }
      return true
    } catch is WorkspaceFile.Busy where retries > 0 {
      // Rebuild from the current tabs after contention, never replay old bytes.
      scheduleSave(retries: retries - 1)
      return false
    } catch {
      if !saveError { saveError = true }
      return false
    }
  }
  func restore() {
    let rows = workspaceFile.read { Engine(rawValue: $0) != nil }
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
    if c.hasDraft {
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
#endif

#if !WORKSPACE_TEST
struct ContextTokenDetails: Sendable, Equatable {
  let input: Int?, output: Int?, cached: Int?, reasoning: Int?

  static func count(_ raw: Any?, minimum: Int = 0) -> Int? {
    guard let n = WireJSON.integerID(raw), n >= minimum else { return nil }
    return n
  }

  // The last sample is independent of the running totals. Zero is a
  // measurement, while absent or malformed counters stay unknown.
  static func read(_ last: JSON, historical: Bool = false) -> Self? {
    func field(_ live: String, _ log: String) -> Int? {
      count(last[historical ? log : live])
    }
    let input = field("inputTokens", "input_tokens")
    let output = field("outputTokens", "output_tokens")
    let cached = field("cachedInputTokens", "cached_input_tokens")
    let reasoning = field("reasoningOutputTokens", "reasoning_output_tokens")
    guard input != nil || output != nil || cached != nil || reasoning != nil else { return nil }
    return Self(input: input, output: output, cached: cached, reasoning: reasoning)
  }
}

struct HistoricUsage: Sendable {
  let used: Int?, limit: Int?, total: Int?
  let details: ContextTokenDetails?
  #if compiler(>=6.2)
    @concurrent
  #endif
  nonisolated static func load(_ path: String, sessionID: String) async -> HistoricUsage? {
    latest(path, sessionID: sessionID)
  }

  // Only the first record owns the rollout. A fork can contain additional
  // session_meta rows copied from ancestors. Bound even a malformed header.
  private static func metadata(_ file: FileHandle) throws -> JSON? {
    var line = Data()
    while line.count < 1 << 20, !Task.isCancelled,
      let block = try file.read(upToCount: 65536), !block.isEmpty {
      let part = block.prefix { $0 != 10 }
      line.append(part)
      if part.count < block.count {
        guard let row = WireJSON.object(line), row.str("type") == "session_meta" else { return nil }
        return row.obj("payload")
      }
    }
    return nil
  }

  static func latest(_ path: String, sessionID: String? = nil) -> HistoricUsage? {
    // The CLI may be using a separate home. Resolve both sides before
    // accepting its log path so a symlink cannot escape the session roots.
    let home = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap {
      $0.isEmpty ? nil : URL(fileURLWithPath: $0)
    } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    let root = home.resolvingSymlinksInPath().path
    let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
    guard url.pathExtension == "jsonl",
      ["sessions", "archived_sessions"].contains(where: {
        url.path.hasPrefix(root + "/" + $0 + "/")
      }),
      let f = try? FileHandle(forReadingFrom: url)
    else { return nil }
    defer { try? f.close() }
    var fork: String?
    if let sessionID {
      guard !sessionID.isEmpty, let meta = try? metadata(f),
        SourceText.identical(meta.str("id"), sessionID) else { return nil }
      if !meta.str("forked_from_id").isEmpty { fork = sessionID }
    }
    guard let length = try? f.seekToEnd() else { return nil }
    var end = length
    var tail = Data()
    let marker = Data("\"token_count\"".utf8)
    let boundary = Data("\"compacted\"".utf8)
    let settings = Data("\"thread_settings_applied\"".utf8)
    var candidate: HistoricUsage?
    while end > 0 && !Task.isCancelled {
      let begin = end > 262144 ? end - 262144 : 0
      do {
        try f.seek(toOffset: begin)
        var data = try f.read(upToCount: Int(end - begin)) ?? Data()
        data.append(tail)
        let lines = data.split(separator: 10, omittingEmptySubsequences: false)
        for line in lines.dropFirst(begin == 0 ? 0 : 1).reversed()
        where candidate == nil
          ? line.range(of: marker) != nil || line.range(of: boundary) != nil
          : line.range(of: settings) != nil {
          guard let row = try? JSONSerialization.jsonObject(with: line) as? JSON else {
            if line.range(of: boundary) != nil { return nil }
            continue
          }
          let payload = row.obj("payload")
          if row.str("type") == "compacted" || payload.str("type") == "compacted" { return nil }
          // A fork's first settings event separates inherited counters
          // from the child's own usage. Never attribute a replay to it.
          if let candidate, let fork, payload.str("type") == "thread_settings_applied",
            SourceText.identical(payload.str("thread_id"), fork) { return candidate }
          guard candidate == nil, payload.str("type") == "token_count",
            let info = payload["info"] as? JSON else { continue }
          let last = info.obj("last_token_usage")
          let value = HistoricUsage(
            used: ContextTokenDetails.count(last["total_tokens"]),
            limit: ContextTokenDetails.count(info["model_context_window"], minimum: 1),
            total: ContextTokenDetails.count(info.obj("total_token_usage")["total_tokens"]),
            details: ContextTokenDetails.read(last, historical: true))
          if value.used != nil || value.limit != nil || value.total != nil || value.details != nil {
            if fork == nil { return value }
            candidate = value
          }
        }
        // Replacement history may contain multi-megabyte images. A marker
        // in the discarded part of a split row must still stop the search.
        let partial = lines.first ?? Data()
        if candidate == nil, partial.count > 8192, partial.range(of: boundary) != nil { return nil }
        tail = Data(partial.prefix(8192))
      } catch { return nil }
      end = begin
    }
    return nil
  }
}
#endif
