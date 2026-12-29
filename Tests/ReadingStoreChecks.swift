import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// Exercise the same disk format and delayed writer in the native scroll
// suite and the offline workspace tests. Both supply a temporary folder.
@MainActor enum ReadingStoreChecks {
  static func run(_ root: URL) async throws {
    let setting = "Tandem.restoreReading"
    let defaults = UserDefaults.standard
    let previous = defaults.object(forKey: setting)
    defer { defaults.set(previous, forKey: setting) }
    defaults.set(true, forKey: setting)
    let url = root.appendingPathComponent("bookmarks.plist")
    let store = ReadingStore(url)
    store.clear()
    store.set(.init(row: "a/t1/answer/0", offset: 87.5), for: "Codex/first")
    // No workspace save here. An idle application still needs to checkpoint.
    for _ in 0..<40 {
      if FileManager.default.fileExists(atPath: store.file.path) { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    let disk = ReadingStore(url)
    precondition(disk.position("Codex/first")?.offset == 87.5)
    precondition(disk.position("Codex/second") == nil)
    let attrs = try FileManager.default.attributesOfItem(atPath: disk.file.path)
    precondition((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    disk.set(.init(row: "phase", offset: 1), for: "Codex/invalid")
    disk.set(.init(row: "m/value", offset: .nan), for: "Codex/invalid")
    precondition(disk.position("Codex/invalid") == nil)
    let start = Date()
    for i in 0..<256 {
      disk.set(.init(row: "m/\(i)", offset: 1, touched: start.addingTimeInterval(Double(i + 1))),
        for: "Codex/\(i)")
    }
    disk.flush()
    let reloaded = ReadingStore(url)
    precondition(reloaded.position("Codex/first") == nil)
    for i in 0..<256 { precondition(reloaded.position("Codex/\(i)")?.row == "m/\(i)") }
    defaults.set(false, forKey: setting)
    precondition(reloaded.position("Codex/0") == nil)
    reloaded.clear()
    reloaded.set(.init(row: "m/disabled", offset: 1), for: "Codex/0")
    reloaded.flush()
    precondition(!FileManager.default.fileExists(atPath: reloaded.file.path))
    defaults.set(true, forKey: setting)
    try Data("corrupt".utf8).write(to: reloaded.file)
    let damaged = ReadingStore(url)
    precondition(damaged.position("Codex/0") == nil)
    damaged.clear()
    print("PASS reading store debounce, permissions, validation, eviction, disabled setting, corrupt data")

    let fs = FileManager.default
    damaged.set(.init(row: "m/pending", offset: 4), for: "Codex/pending")
    try fs.createDirectory(at: damaged.file, withIntermediateDirectories: false)
    let nested = damaged.file.appendingPathComponent("unrelated.txt")
    let original = Data("unrelated".utf8)
    try original.write(to: nested)
    precondition(!damaged.clear() && fs.fileExists(atPath: nested.path))
    precondition(damaged.position("Codex/pending")?.offset == 4)
    let other = root.appendingPathComponent(UUID().uuidString)
    defer { try? fs.removeItem(at: other) }
    try fs.moveItem(at: nested, to: other)
    try fs.removeItem(at: damaged.file)
    try fs.createSymbolicLink(at: damaged.file, withDestinationURL: other)
    damaged.flush()
    precondition(!damaged.clear())
    let untouched = try Data(contentsOf: other)
    precondition(untouched == original && damaged.position("Codex/pending")?.offset == 4)
    try fs.removeItem(at: damaged.file)
    damaged.flush()
    precondition(ReadingStore(url).position("Codex/pending")?.offset == 4)
    precondition(damaged.clear() && damaged.clear() && damaged.position("Codex/pending") == nil)
    print("PASS bookmark reset preserves directories, symbolic links and pending edits on failure")
    try checkRowIDs(root)
    try checkLineHints(root)
    try await checkReturnToLatest(root)
    try await checkPeers(root)
    try checkBackupNotice(root)
  }

  private static func checkRowIDs(_ root: URL) throws {
    let url = root.appendingPathComponent("rows.plist")
    let first = ReadingStore(url), second = ReadingStore(url)
    let a = "Codex/one", b = "Codex/two"
    let composed = ReadingStore.Position(row: "m/t/caf\u{e9}", offset: 87.5)
    let decomposed = ReadingStore.Position(row: "m/t/cafe\u{301}", offset: 87.5)
    // Start with a file from the previous encoder. An edit to just the
    // source bytes of the row must survive even at the same scroll offset.
    try PropertyListEncoder().encode([a: composed]).write(to: first.file)
    precondition(first.position(a)?.row.utf8.elementsEqual(composed.row.utf8) == true)
    first.set(decomposed, for: a)
    precondition(first.position(a)?.row.utf8.elementsEqual(decomposed.row.utf8) == true)
    second.set(composed, for: b)
    first.flush()
    second.flush()

    let bytes = try Data(contentsOf: first.file)
    let old = try PropertyListDecoder().decode([String: ReadingStore.Position].self, from: bytes)
    precondition(old[a]?.row.utf8.elementsEqual(decomposed.row.utf8) == true && old[a]?.offset == 87.5)
    precondition(old[b]?.row.utf8.elementsEqual(composed.row.utf8) == true && old[b]?.offset == 87.5)
    let reopened = ReadingStore(url)
    let mark = ReadingStore.Position(row: "m/\u{301}id", offset: -1.25)
    reopened.set(mark, for: b)
    reopened.flush()
    let fresh = ReadingStore(url)
    precondition(fresh.position(a)?.row.utf8.elementsEqual(decomposed.row.utf8) == true)
    precondition(fresh.position(b)?.row.utf8.elementsEqual(mark.row.utf8) == true && fresh.position(b)?.offset == -1.25)
    print("PASS exact bookmark rows at equal offsets across peers and legacy plists")
  }

  private static func checkLineHints(_ root: URL) throws {
    let url = root.appendingPathComponent("reading-lines.plist")
    let store = ReadingStore(url)
    let key = "Codex/long", row = "a/t/reply/0"
    let hint = ReadingStore.Line(section: 2, line: 4, character: 1700, length: 3256, inset: 4.25)
    var captures = 0
    for offset in 1...200 {
      store.set(.init(row: row, offset: Double(offset)), for: key) { mark in
        precondition(mark.offset == 200)
        captures += 1
        return hint
      }
    }
    precondition(captures == 0)
    store.resolveLine(key) // Eviction precedes the delayed writer.
    precondition(captures == 1 && store.position(key)?.line == hint)
    store.set(.init(row: row, offset: 201), for: "Codex/other") { _ in
      captures += 1
      return hint
    }
    store.flush()
    precondition(captures == 2)
    let copy = ReadingStore(url)
    precondition(copy.position(key)?.line == hint && copy.position("Codex/other")?.line == hint)
    let originalTime = copy.position(key)?.touched
    copy.set(.init(row: row, offset: 200), for: key) { _ in preconditionFailure("Recaptured an unchanged bookmark") }
    copy.flush()
    precondition(copy.position(key)?.touched == originalTime && copy.position(key)?.line == hint)
    let bytes = try Data(contentsOf: store.file)
    struct Legacy: Decodable { let row: String, offset: Double, touched: Date }
    let old = try PropertyListDecoder().decode([String: Legacy].self, from: bytes)
    precondition(old[key]?.row == row && old[key]?.offset == 200)
    var records = try PropertyListSerialization.propertyList(from: bytes, format: nil) as! [String: [String: Any]]
    let fields = records[key]!["line"] as! [String: Any]
    precondition(Set(fields.keys) == ["section", "line", "character", "length", "inset"])
    precondition(fields.values.allSatisfy { $0 is NSNumber })
    for broken: Any in ["bad", ["character": -1], fields.merging(["character": -1]) { $1 },
      fields.merging(["inset": Double.infinity]) { $1 }, fields.merging(["length": 1]) { $1 }] {
      records[key]?["line"] = broken
      try PropertyListSerialization.data(fromPropertyList: records, format: .binary, options: 0).write(to: store.file)
      let recovered = ReadingStore(url)
      precondition(recovered.position(key)?.line == nil && recovered.position(key)?.offset == 200)
      precondition(recovered.position("Codex/other")?.line == hint)
    }
    store.set(.init(row: row, offset: 202), for: key) { _ in preconditionFailure("Captured after return") }
    store.set(nil, for: key)
    store.flush()
    precondition(ReadingStore(url).position(key) == nil)
    store.set(.init(row: row, offset: 203), for: key) { _ in preconditionFailure("Captured after clear") }
    precondition(store.clear())
    store.resolveLine(key)
    print("PASS deferred numeric glyph bookmarks, legacy read, malformed hints, eviction, return and reset")
  }

  private static func checkBackupNotice(_ root: URL) throws {
    let fs = FileManager.default
    let suite = "Tandem.recovery-tests." + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let url = root.appendingPathComponent("last-save.plist")
    var workspace = WorkspaceFile(url)
    func conflict() throws -> URL {
      try Data("invalid workspace".utf8).write(to: url, options: .atomic)
      precondition(workspace.read().isEmpty && workspace.needsBackup)
      let chat = SavedChat(engine: "Codex", id: "", title: "测试", path: root.path,
        draft: "留到下次打开", images: [], active: true)
      return try workspace.write([chat])!
    }
    let first = try conflict()
    let notice = WorkspaceRecoveryHint(url, defaults: defaults)
    notice.update(from: nil, to: first)
    let reopened = WorkspaceRecoveryHint(url, defaults: UserDefaults(suiteName: suite)!)
    precondition(reopened.pending == first)
    let newer = try conflict()
    reopened.update(from: first, to: newer)
    notice.update(from: first, to: nil)
    precondition(notice.pending == newer)
    notice.update(from: newer, to: nil)
    precondition(reopened.pending == nil && fs.fileExists(atPath: newer.path))
    notice.update(from: nil, to: url)
    precondition(notice.pending == nil)
    notice.update(from: nil, to: first)
    try fs.removeItem(at: first)
    precondition(reopened.pending == nil)
    try fs.createSymbolicLink(at: first, withDestinationURL: newer)
    precondition(reopened.pending == nil)
    print("PASS quit-time recovery notice, dismissal, newer backup, missing file and redirected path")
  }

  private static func checkReturnToLatest(_ root: URL) async throws {
    let fs = FileManager.default
    let url = root.appendingPathComponent("latest.plist")
    let current = ReadingStore(url)
    let key = "Codex/shared", other = "Codex/other"
    func records() throws -> [String: ReadingStore.Position] {
      try PropertyListDecoder().decode([String: ReadingStore.Position].self, from: Data(contentsOf: current.file))
    }
    // Visiting a conversation at the bottom should not create any records.
    for i in 0..<300 { current.set(nil, for: "Codex/\(i)") }
    current.set(.init(row: "m/ignored", offset: 1), for: "")
    current.flush()
    precondition(!fs.fileExists(atPath: current.file.path))

    for checkpoint in [true, false] {
      current.set(.init(row: "m/original", offset: 1), for: key)
      if checkpoint { current.flush() }
      let delayed = ReadingStore(url)
      delayed.set(.init(row: "m/older", offset: 2), for: key)
      delayed.set(.init(row: "m/other", offset: 3), for: other)
      try await Task.sleep(for: .milliseconds(2))
      current.set(.init(row: "", offset: 0), for: key)
      precondition(current.position(key)?.offset == 1)
      current.set(nil, for: key)
      current.flush()
      delayed.flush()
      let reopened = ReadingStore(url)
      precondition(delayed.position(key) == nil && reopened.position(key) == nil)
      precondition(reopened.position(other)?.offset == 3)
      let saved = try records()
      precondition(saved[key]?.valid == false && saved[key]?.row.isEmpty == true)

      delayed.set(.init(row: "m/newer", offset: 4), for: key)
      delayed.flush()
      precondition(ReadingStore(url).position(key)?.offset == 4)
      // In the opposite order, a delayed removal must not erase a newer read.
      delayed.set(nil, for: key)
      try await Task.sleep(for: .milliseconds(2))
      current.set(.init(row: "m/resumed", offset: 5), for: key)
      current.flush()
      delayed.flush()
      precondition(ReadingStore(url).position(key)?.offset == 5)
      current.set(nil, for: key)
      current.flush()
      precondition(current.clear() && !fs.fileExists(atPath: current.file.path))
    }
    // Legacy readers reject the entire file if it has more than 256 keys.
    current.set(.init(row: "m/old", offset: 1), for: key)
    current.set(nil, for: key)
    for i in 0..<256 { current.set(.init(row: "m/\(i)", offset: 1), for: "Codex/\(i)") }
    current.flush()
    let full = try records()
    precondition(full.count == 256 && full.values.allSatisfy(\.valid))
    print("PASS return to latest across delayed peer saves, newer reads, reset and legacy capacity")
  }

  private static func checkPeers(_ root: URL) async throws {
    let fs = FileManager.default
    let url = root.appendingPathComponent("peers.plist")
    let first = ReadingStore(url), second = ReadingStore(url)
    let shared = "Codex/shared", other = "Codex/other"
    // A clear before the first checkpoint must also invalidate pending edits.
    second.set(.init(row: "m/old", offset: 1), for: shared)
    precondition(first.clear())
    second.flush()
    precondition(!fs.fileExists(atPath: first.file.path))
    second.set(.init(row: "m/early", offset: 2), for: shared)
    try await Task.sleep(for: .milliseconds(2))
    first.set(.init(row: "m/new", offset: 3), for: shared)
    first.flush()
    second.set(.init(row: "m/other", offset: 4), for: other)
    second.flush()
    let merged = ReadingStore(url)
    precondition(merged.position(shared)?.offset == 3 && merged.position(other)?.offset == 4)
    second.set(.init(row: "m/stale", offset: 5), for: shared)
    precondition(first.clear())
    second.set(.init(row: "m/after", offset: 6), for: other)
    second.flush()
    precondition(ReadingStore(url).position(shared) == nil && ReadingStore(url).position(other)?.offset == 6)

    let lock = root.appendingPathComponent(".\(first.file.lastPathComponent).lock")
    let stamp = try Data(contentsOf: lock)
    let attrs = try fs.attributesOfItem(atPath: lock.path)
    precondition(stamp.count == MemoryLayout<TimeInterval>.size &&
      (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    let unsafe = ReadingStore(root.appendingPathComponent(UUID().uuidString + ".plist"))
    let badLock = root.appendingPathComponent(".\(unsafe.file.lastPathComponent).lock")
    try fs.linkItem(at: lock, to: badLock)
    precondition(!unsafe.clear())
    try fs.removeItem(at: badLock)
    let original = try Data(contentsOf: lock)
    precondition(original == stamp)
    precondition(mkfifo(badLock.path, 0o600) == 0 && !unsafe.clear())
    try fs.removeItem(at: badLock)
    let fd = open(lock.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
    precondition(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0)
    defer { close(fd) }
    first.set(.init(row: "m/held", offset: 7), for: shared)
    first.flush()
    precondition(!first.clear() && ReadingStore(url).position(shared) == nil)
    precondition(flock(fd, LOCK_UN) == 0)
    for _ in 0..<40 where ReadingStore(url).position(shared) == nil {
      try await Task.sleep(for: .milliseconds(25))
    }
    precondition(ReadingStore(url).position(shared)?.offset == 7)
    precondition(flock(fd, LOCK_EX | LOCK_NB) == 0)
    first.set(.init(row: "m/cancel", offset: 8), for: shared)
    first.flush()
    precondition(flock(fd, LOCK_UN) == 0 && first.clear())
    try await Task.sleep(for: .milliseconds(150))
    precondition(!fs.fileExists(atPath: first.file.path))
    print("PASS peer bookmark merge, pending reset, nonblocking retry and cancellation")

    let left = ReadingStore(url), right = ReadingStore(url)
    precondition(left.position(shared) == nil && right.position(shared) == nil)
    let start = Date()
    for i in 0..<300 {
      let mark = ReadingStore.Position(row: "m/\(i)", offset: 1, touched: start.addingTimeInterval(Double(i)))
      (i < 150 ? left : right).set(mark, for: "Codex/\(i)")
    }
    left.flush()
    right.flush()
    let both = ReadingStore(url)
    for i in 0..<300 { precondition((both.position("Codex/\(i)") != nil) == (i >= 44)) }
    precondition(both.clear())
    print("PASS merged bookmark limit across two independent stores")
  }
}
