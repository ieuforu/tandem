import Foundation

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
  }
}
