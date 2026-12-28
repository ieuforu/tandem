import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@main struct WorkspaceFileTest {
  static func checkFolders(in base: URL) throws {
    let fs = FileManager.default
    let first = base.appendingPathComponent("项目 # %20 🐈", isDirectory: true)
    let next = base.appendingPathComponent("second", isDirectory: true)
    let old = base.appendingPathComponent("gone", isDirectory: true)
    let file = first.appendingPathComponent("notes.txt")
    for dir in [first, next, old] { try fs.createDirectory(at: dir, withIntermediateDirectories: true) }
    try Data("hello".utf8).write(to: file)
    try fs.removeItem(at: old)
    let checks = ProjectFolders([first, file, next, first, old, next,
      URL(string: "https://example.invalid/work/")!, URL(string: "file://unknown.invalid/")!,
      URL(string: "file:///%00")!, URL(string: "file:///?q=work")!])
    precondition(checks.paths.map { Data($0.utf8) } == [Data(first.path.utf8), Data(next.path.utf8)])
    precondition(checks.rejected == 6)
    precondition(ProjectFolders([]).paths.isEmpty)
    try fs.removeItem(at: base)
    print("PASS Finder folder order, repeated URLs, literal percent, missing paths and nonlocal items")
  }

  @MainActor static func checkProjectCheck(in folder: URL) async throws {
    var waiting: String?
    let check = ProjectFolderCheck { waiting = $0 }
    func waitFor(_ done: () -> Bool) async throws {
      for _ in 0..<400 {
        if done() { return }
        try await Task.sleep(for: .milliseconds(5))
      }
      preconditionFailure("Project lookup stalled")
    }
    let path = folder.path
    precondition(ProjectFolders.available(path))
    precondition(!ProjectFolders.available(path + "/workspace.plist"))
    precondition(!ProjectFolders.available(".") && !ProjectFolders.available(path + "\0"))
    let started = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    var results: [String] = []
    let first = path + "/é", second = path + "/e\u{301}"
    check.start(first, verify: { _ in
      started.signal()
      precondition(resume.wait(timeout: .now() + 5) == .success)
      finished.signal()
      return false
    }) { _ in results.append("stale") }
    try await waitFor { started.wait(timeout: .now()) == .success }
    try await waitFor { waiting != nil }
    precondition(check.pending && SourceText.identical(waiting!, first))
    check.start(first, verify: { _ in preconditionFailure("Duplicate lookup") }) { _ in results.append("old") }
    check.start(second, verify: { _ in true }) { ok in
      precondition(ok)
      results.append("new")
    }
    try await waitFor { !check.pending }
    precondition(results == ["new"] && waiting == nil)
    resume.signal()
    try await waitFor { finished.wait(timeout: .now()) == .success }
    check.start(path) { _ in results.append("cancelled") }
    check.cancel()
    precondition(!check.pending)
    check.start(path) { _ in results.append("replaced") }
    check.start(path) { ok in
      precondition(ok)
      results.append("latest")
    }
    try await waitFor { !check.pending }
    precondition(results == ["new", "latest"])
    print("PASS stalled project lookup, exact paths, duplicate requests, newer selection and cancellation")
  }

  static func checkSpellings(in folder: URL) throws {
    let url = folder.appendingPathComponent("spellings.plist")
    var file = WorkspaceFile(url)
    func verify(_ rows: [SavedChat]) throws -> [SavedChat] {
      try file.write(rows)
      let saved = file.read()
      precondition(!file.needsBackup && rows.elementsEqual(saved, by: { $0.matches($1) }))
      let unchanged = try file.plan(saved)
      precondition(unchanged == nil)
      return saved
    }
    let variants = [("é", "e\u{301}"), ("K", "K"), ("각", "각"),
      ("a\u{340}", "a\u{300}"), ("\u{feff}中é\r\n", "\u{feff}中e\u{301}\r\n")]
    for (a, b) in variants {
      for (one, two) in [(a, b), (b, a)] {
        // An empty draft still needs the original path when reopened.
        let rows = [one, two].map {
          SavedChat(engine: "Codex", id: "id-\($0)", title: $0, path: "/Dir-\($0)",
            draft: "", images: [], active: false)
        }
        _ = try verify(rows)
        // A draft can be the only other occurrence of the project path.
        var mixed = rows[0]
        mixed.draft = rows[1].path
        mixed.images = [Data([0, 1, 255])]
        _ = try verify([mixed])
      }
    }
    #if os(Linux)
      // A normalization-sensitive volume can store both directories.
      let urls = ["Dir-é", "Dir-e\u{301}"].map { folder.appendingPathComponent($0, isDirectory: true) }
      for (i, dir) in urls.enumerated() {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        try Data([UInt8(i)]).write(to: dir.appendingPathComponent("marker"))
      }
      let rows = ProjectFolders(urls).paths.map {
        SavedChat(engine: "Codex", id: "", title: "", path: $0, draft: "", images: [], active: false)
      }
      let markers = try verify(rows).map {
        try Data(contentsOf: URL(fileURLWithPath: $0.path).appendingPathComponent("marker"))
      }
      precondition(markers == [Data([0]), Data([1])])
    #endif
    // Old workspaces may have only draftUTF8. A stale or malformed byte
    // field must never substitute an unrelated path, session or title.
    var legacy = SavedChat(engine: "Codex", id: "a", title: "标题", path: "/project",
      draft: "é", images: [], active: true, draftUTF8: Data("e\u{301}".utf8))
    for stale in [false, true] {
      if stale {
        legacy.pathUTF8 = Data("/other".utf8)
        legacy.idUTF8 = Data("b".utf8)
        legacy.titleUTF8 = Data([255])
      }
      try PropertyListEncoder().encode([legacy]).write(to: url)
      let restored = file.read()
      precondition(restored.count == 1 && restored[0].matches(legacy))
      precondition(restored[0].restoredDraft.utf8.elementsEqual("e\u{301}".utf8))
    }
    print("PASS exact workspace paths, IDs, titles, cross-field draft collisions and legacy byte fields")
  }

  static func checkChanges(in folder: URL) throws {
    let fs = FileManager.default
    let url = folder.appendingPathComponent("drafts.plist")
    func inode() throws -> UInt64 {
      let attrs = try fs.attributesOfItem(atPath: url.path)
      return (attrs[.systemFileNumber] as! NSNumber).uint64Value
    }
    func copies() throws -> [URL] {
      try fs.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasPrefix("drafts.recovery-") }
    }
    var first = WorkspaceFile(url), second = WorkspaceFile(url)
    var rows = [SavedChat(engine: "Codex", id: "a", title: "草稿", path: "/project",
      draft: "笔记 é", images: [Data(repeating: 255, count: 1 << 20)], active: true)]
    precondition(second.read().isEmpty)
    try first.write(rows)
    let original = try inode()
    // A second app can have started before the first workspace existed.
    try second.write([])
    for _ in 0..<10 { try first.write(rows) }
    let unchanged = try inode()
    precondition(original == unchanged)
    var stale = second.read()
    rows[0].draft = "笔记 e\u{301}"
    try first.write(rows)
    let newer = try Data(contentsOf: url)
    try second.write(stale)
    let afterQuit = try Data(contentsOf: url)
    let initialBackups = try copies()
    precondition(newer == afterQuit && initialBackups.isEmpty)
    let actual = try PropertyListDecoder().decode([SavedChat].self, from: afterQuit)
    precondition(actual[0].restoredDraft.utf8.elementsEqual(rows[0].draft.utf8))

    // If the stale copy has its own edits, preserve both workspaces.
    stale[0].images = [Data(repeating: 254, count: 1 << 20)]
    let recovery = try second.write(stale)
    stale[0].active = false
    let ordinary = try second.write(stale)
    let preserved = try copies()
    precondition(preserved.count == 1 && ordinary == nil)
    precondition(recovery?.resolvingSymlinksInPath() == preserved[0].resolvingSymlinksInPath())
    let backup = try Data(contentsOf: preserved[0])
    let attrs = try fs.attributesOfItem(atPath: preserved[0].path)
    precondition(backup == newer && (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    let changed = second.read()
    precondition(changed.count == 1 && !changed[0].active && changed[0].images == stale[0].images)
    try fs.moveItem(at: url, to: folder.appendingPathComponent("aside.plist"))
    try second.write(changed)
    precondition(second.read().count == 1)
    print("PASS unchanged attachment saves, exact Unicode changes, stale quit and two edited workspaces")
  }

  static func checkRetry(in folder: URL, rows: [SavedChat]) throws {
    let fs = FileManager.default
    let url = folder.appendingPathComponent("busy.plist")
    var file = WorkspaceFile(url)
    let damaged = Data([0, 1, 255])
    try damaged.write(to: url)
    precondition(file.read().isEmpty && file.needsBackup)
    let lock = open(folder.appendingPathComponent(".busy.plist.lock").path, O_CREAT | O_RDWR, 0o600)
    precondition(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0)
    do {
      try file.write(rows)
      preconditionFailure("saved through another writer's lock")
    } catch is WorkspaceFile.Busy { precondition(file.needsBackup) }
    close(lock)
    try file.write([])
    let unchanged = try Data(contentsOf: url)
    precondition(unchanged == damaged)
    try file.write(rows)
    let saved = try Data(contentsOf: url)
    let files = try fs.contentsOfDirectory(atPath: folder.path)
    precondition(!file.needsBackup && saved != damaged && !files.contains { $0.hasPrefix(".workspace-") })
    precondition(files.filter { $0.hasPrefix("busy.recovery-") }.count == 1)
    print("PASS concurrent save fails without replacing the original, private staging cleaned, retry succeeds")
  }

  static func checkExternalEdits(in folder: URL, rows: [SavedChat]) throws {
    let fs = FileManager.default
    let url = folder.appendingPathComponent("changed.plist")
    func backups() throws -> [Data] {
      try fs.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasPrefix("changed.recovery-") }
        .map { try Data(contentsOf: $0) }
    }
    var file = WorkspaceFile(url)
    var empty = WorkspaceFile(url)
    precondition(empty.read().isEmpty)
    try file.write(rows)
    try fs.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    try file.write(rows)
    let repaired = try fs.attributesOfItem(atPath: url.path)
    let beforeDamage = try backups()
    precondition((repaired[.posixPermissions] as? NSNumber)?.intValue == 0o600 && beforeDamage.isEmpty)
    let damaged = Data([0, 255])
    try damaged.write(to: url, options: .atomic)
    try empty.write([])
    let untouchedDamage = try Data(contentsOf: url)
    precondition(untouchedDamage == damaged)
    try file.write(rows)
    let restored = try PropertyListDecoder().decode([SavedChat].self, from: Data(contentsOf: url))
    let copies = try backups()
    precondition(restored.elementsEqual(rows, by: { $0.matches($1) }) && copies == [damaged])

    var unknown = rows[0]
    unknown.engine = "another engine"
    unknown.draft = "keep this"
    try file.write(rows + [unknown])
    let full = try Data(contentsOf: url)
    var older = WorkspaceFile(url)
    var known = older.read { $0 == "Codex" }
    precondition(known.count == rows.count && older.needsBackup)
    let idle = try older.write(known)
    let untouched = try Data(contentsOf: url)
    precondition(untouched == full && idle == nil)
    known[0].draft = "changed"
    let backup = try older.write(known)
    let final = try backups()
    precondition(backup != nil && !older.needsBackup && final.count == 2 && final.contains(full))
    precondition(older.read().first?.draft == "changed")
    print("PASS private mode repair, damaged external edit and partial engine restore with original preserved")
  }

  static func checkUnusualPaths(in folder: URL, rows: [SavedChat]) throws {
    let fs = FileManager.default
    let url = folder.appendingPathComponent("links.plist")
    let lock = folder.appendingPathComponent(".links.plist.lock")
    let alias = folder.appendingPathComponent("other.plist")
    let original = try SavedChat.encoded(rows)
    try original.write(to: alias)
    try fs.setAttributes([.posixPermissions: 0o644], ofItemAtPath: alias.path)
    var file = WorkspaceFile(url)
    func reject(_ target: URL) throws {
      let before = try fs.attributesOfItem(atPath: target.path)
      precondition(file.read().isEmpty && file.needsBackup == (target == url))
      do {
        try file.write(rows)
        preconditionFailure("saved through an unsafe workspace or lock")
      } catch {}
      let after = try fs.attributesOfItem(atPath: target.path)
      precondition((before[.systemFileNumber] as? NSNumber) == (after[.systemFileNumber] as? NSNumber))
      try fs.removeItem(at: target)
    }
    for target in [url, lock] {
      try fs.createSymbolicLink(at: target, withDestinationURL: alias)
      try reject(target)
      precondition(mkfifo(target.path, 0o600) == 0)
      try reject(target)
    }
    try fs.linkItem(at: alias, to: lock)
    try reject(lock)

    // Repair our own permissions without changing the original's mode.
    try fs.linkItem(at: alias, to: url)
    let loaded = file.read()
    precondition(loaded.elementsEqual(rows, by: { $0.matches($1) }))
    let recovery = try file.write(loaded)
    let other = try Data(contentsOf: alias)
    let aliasAttrs = try fs.attributesOfItem(atPath: alias.path)
    let ours = try fs.attributesOfItem(atPath: url.path)
    precondition(recovery == nil && other == original)
    precondition((aliasAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o644)
    precondition((ours[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    print("PASS workspace and lock refuse symbolic links and pipes, permission repair isolates hard links")
  }

  static func checkLargeFiles(in folder: URL, rows: [SavedChat]) throws {
    let url = folder.appendingPathComponent("large.plist")
    let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    precondition(fd >= 0 && ftruncate(fd, 16 << 20) == 0)
    let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var file = WorkspaceFile(url)
    precondition(file.read().isEmpty && file.needsBackup)
    try file.write([])
    try output.write(contentsOf: Data("bplist00".utf8))
    try output.close()
    precondition(file.read().isEmpty && file.needsBackup)
    let recovery = try file.write(rows)!
    let attrs = try FileManager.default.attributesOfItem(atPath: recovery.path)
    precondition((attrs[.size] as? NSNumber)?.intValue == 16 << 20)
    let input = try FileHandle(forReadingFrom: recovery)
    let head = try input.read(upToCount: 8)
    try input.close()
    precondition(head == Data("bplist00".utf8))

    // Keep large attachments readable in both binary and text workspaces.
    var row = rows[0]
    row.images = [Data(repeating: 0, count: 1 << 20)]
    let encoder = PropertyListEncoder()
    encoder.outputFormat = .xml
    let xml = try encoder.encode([row])
    let body = String(decoding: xml, as: UTF8.self).drop(while: { $0 != "\n" })
    for bytes in [try SavedChat.encoded([row]), xml, String(body).data(using: .utf16)!] {
      try bytes.write(to: url)
      precondition(file.read().first?.matches(row) == true && !file.needsBackup)
    }
    print("PASS sparse damaged original preserved and large binary, XML and UTF-16 attachments restored")
  }

  @MainActor static func checkBackground(in folder: URL, rows: [SavedChat]) async throws {
    let fs = FileManager.default
    let url = folder.appendingPathComponent("async.plist")
    var file = WorkspaceFile(url), reader = WorkspaceFile(url)
    try file.write(rows)
    var edit = rows
    edit[0].draft = "earlier"
    let cancelled = try file.plan(edit)!
    let task = Task { try await cancelled.stageInBackground() }
    task.cancel()
    do {
      try await task.value
      preconditionFailure("cancelled preparation succeeded")
    } catch is CancellationError {}
    let files = try fs.contentsOfDirectory(atPath: folder.path)
    precondition(!files.contains { $0.hasPrefix(".workspace-") })
    precondition(reader.read().elementsEqual(rows, by: { $0.matches($1) }))

    let slow = try file.plan(edit)!
    try await slow.stageInBackground()
    edit[0].draft = "manual close"
    try file.write(edit)
    do {
      _ = try file.commit(slow)
      preconditionFailure("late autosave replaced a newer write")
    } catch is CancellationError {}
    precondition(reader.read().first?.draft == "manual close")

    edit[0].draft = "local"
    let pending = try file.plan(edit)!
    try await pending.stageInBackground()
    edit[0].draft = "other app"
    try reader.write(edit)
    let other = try Data(contentsOf: url)
    let recovered = try file.commit(pending)!
    let backup = try Data(contentsOf: recovered)
    precondition(backup == other && reader.read().first?.draft == "local")
    print("PASS cancelled staging, manual close before late autosave and peer edits during background save")
  }

  static func main() async throws {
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
    try checkFolders(in: folder.appendingPathComponent("Finder", isDirectory: true))
    try await checkProjectCheck(in: folder)
    try checkSpellings(in: folder)
    try checkChanges(in: folder)
    try checkRetry(in: folder, rows: rows)
    try checkExternalEdits(in: folder, rows: rows)
    try checkUnusualPaths(in: folder, rows: rows)
    try checkLargeFiles(in: folder, rows: rows)
    try await checkBackground(in: folder, rows: rows)
    try await ReadingStoreChecks.run(folder)
  }
}
