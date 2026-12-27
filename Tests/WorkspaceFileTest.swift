import Foundation

@main struct WorkspaceFileTest {
  static func main() throws {
    let fs = FileManager.default
    let folder = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? fs.removeItem(at: folder) }
    let url = folder.appendingPathComponent("workspace.plist")
    var file = WorkspaceFile(url)
    precondition(file.read().isEmpty && !file.needsBackup)
    let rows = ["笔记 é", "笔记 e\u{301}"].map {
      SavedChat(engine: "Codex", id: "", title: "草稿", path: "/project", draft: $0,
        images: [Data([1, 2, 3])], active: false)
    }
    try file.write(rows)
    let saved = file.read()
    precondition(saved.count == 2 && !file.needsBackup)
    for (original, copy) in zip(rows, saved) {
      precondition(copy.restoredDraft.utf8.elementsEqual(original.draft.utf8) && copy.images == original.images)
    }
    let damaged = Data([0, 1, 2, 3, 255])
    try damaged.write(to: url)
    precondition(file.read().isEmpty && file.needsBackup)
    try file.write([])
    let untouched = try Data(contentsOf: url)
    precondition(untouched == damaged && file.needsBackup)
    try file.write(rows)
    try file.write([rows[0]])
    precondition(file.read().count == 1 && !file.needsBackup)
    let backups = try fs.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
      .filter { $0.lastPathComponent.hasPrefix("workspace.recovery-") }
    precondition(backups.count == 1)
    let backup = try Data(contentsOf: backups[0])
    precondition(backup == damaged)
    for path in [url, backups[0]] {
      let attrs = try fs.attributesOfItem(atPath: path.path)
      precondition((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }
    try damaged.write(to: url)
    precondition(file.read().isEmpty && file.needsBackup)
    try fs.moveItem(at: url, to: folder.appendingPathComponent("moved.plist"))
    try file.write(rows)
    precondition(file.read().count == 2 && !file.needsBackup)
    var invalid = WorkspaceFile(folder)
    precondition(invalid.read().isEmpty && invalid.needsBackup)
    do {
      try invalid.write(rows)
      preconditionFailure("replaced unreadable workspace without preserving it")
    } catch { precondition(invalid.needsBackup) }
    print("PASS draft bytes and images, failed restore, protected original, single private backup and failed save")
  }
}
