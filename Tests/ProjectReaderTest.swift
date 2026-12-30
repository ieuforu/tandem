import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@main struct ProjectReaderTest {
  static func rejects<T>(_ read: () throws -> T, line: UInt = #line) {
    do {
      _ = try read()
      preconditionFailure("Expected preview to fail", line: line)
    } catch {}
  }

  static func main() async throws {
    try await GitChangeFilterChecks.run()
    let fs = FileManager.default
    let tmp = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
    try await checkListing(tmp.appendingPathComponent("listing"))
    try await PictureReadChecks.run(tmp)
    try await checkDocuments(tmp)
    let root = tmp.appendingPathComponent("repo")
    let child = root.appendingPathComponent("小 目录")
    try fs.createDirectory(at: child, withIntermediateDirectories: true)
    _ = try ProjectReader.git(root, ["init", "--quiet"])
    func write(_ name: String, _ text: String) throws {
      try Data(text.utf8).write(to: root.appendingPathComponent(name))
    }
    try write("tracked.txt", "first\n")
    _ = try ProjectReader.git(root, ["add", "--", "tracked.txt"])
    try write("tracked.txt", "second\n")
    try write("odd.txt", "plain")
    try write("\u{301}odd.txt", "accent")
    let accent = ProjectReader.local("\u{301}odd.txt", root: root)
    precondition(accent?.path.utf8.elementsEqual((root.path + "/\u{301}odd.txt").utf8) == true)
    try write("小 目录/\u{301}file", "nested")
    try write("space \t#%\n.txt", "odd")
    try write("bad\u{fffd}", "valid")
    #if os(Linux)
      // These are distinct sibling directories on a byte-sensitive volume.
      let project = tmp.appendingPathComponent("café")
      let sibling = tmp.appendingPathComponent("cafe\u{301}")
      for folder in [project, sibling] {
        try fs.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data().write(to: folder.appendingPathComponent("image.png"))
      }
      precondition(ProjectReader.local("image.png", root: project) != nil)
      precondition(ProjectReader.local("../cafe\u{301}/image.png", root: project) == nil)
      precondition(ProjectReader.local(sibling.appendingPathComponent("image.png").path, root: project) == nil)
      rejects { try ProjectReader.document(sibling.appendingPathComponent("image.png"), root: project) }
      // Invalid bytes must never select the file with a literal U+FFFD.
      let bytes = Array((root.path + "/bad").utf8CString.dropLast()) + [-1, 0]
      let fd = open(bytes, O_WRONLY | O_CREAT | O_EXCL, 0o600)
      precondition(fd >= 0)
      close(fd)
    #endif
    try write(".gitignore", "ignored.txt\n")
    try write("ignored.txt", "private")
    try Data("outside".utf8).write(to: tmp.appendingPathComponent("outside.txt"))
    for (name, target) in [("link", "ignored.txt"), ("outside", "../outside.txt"), ("broken", "absent")] {
      try fs.createSymbolicLink(atPath: root.appendingPathComponent(name).path, withDestinationPath: target)
    }
    try write("empty", "")
    try write("lf", "one\n\ntwo\n")
    try write("crlf", "one\r\ntwo\r\n")
    try write("separators", "one\rtwo\u{2028}three\nfour")
    try write("nul", "abc\0def")
    try Data([0x80, 0xff, 0xab]).write(to: root.appendingPathComponent("binary"))
    try "中文".data(using: .utf16)!.write(to: root.appendingPathComponent("utf16"))
    try write("clip", String(repeating: "a", count: 256 * 1024 - 1) + "中文")
    let (rows, total) = try ProjectReader.changes(root)
    precondition(rows.count == total && rows.first?.path == "tracked.txt")
    // Keep the first status record and stop inside the next filename.
    let limited = try ProjectReader.changes(root, limit: rows[0].id.count + 7)
    precondition(limited.total == total && limited.items.map(\.id) == [rows[0].id])
    rejects { _ = try ProjectReader.changes(root, limit: 1); return "clean" }
    precondition(Set(rows.map(\.id)).count == rows.count)
    func row(_ name: String) -> Change {
      guard let found = rows.first(where: { $0.path.utf8.elementsEqual(name.utf8) }) else {
        preconditionFailure("Missing \(String(reflecting: name))")
      }
      return found
    }
    func patch(_ name: String) throws -> String { try ProjectReader.patch(root, row(name)) }
    let tracked = try patch("tracked.txt")
    precondition(tracked.contains("已暂存") && tracked.contains("未暂存") && tracked.contains("+second"))
    precondition(Change(path: "é", status: "??").id != Change(path: "e\u{301}", status: "??").id)
    precondition(Change(path: "file", status: "D ").id != Change(path: "file", status: "??").id)
    let nested = try ProjectReader.changes(child).items
    precondition(nested.count == 1 && nested[0].path == "\u{301}file")
    let preview = try ProjectReader.patch(child, nested[0])
    precondition(preview == "+nested")
    #if os(Linux)
      let invalid = rows.filter { !$0.readable }
      precondition(invalid.count == 1)
      rejects { try ProjectReader.patch(root, invalid[0]) }
    #endif
    for (name, expected) in [
      ("odd.txt", "+plain"), ("\u{301}odd.txt", "+accent"), ("space \t#%\n.txt", "+odd"),
      ("bad\u{fffd}", "+valid"), ("empty", "空文件"), ("lf", "+one\n+\n+two"),
      ("separators", "+one\rtwo\u{2028}three\n+four"),
      ("crlf", "+one\n+two"), ("utf16", "+中文"), ("link", "符号链接 → \"ignored.txt\""),
      ("outside", "符号链接 → \"../outside.txt\""), ("broken", "符号链接 → \"absent\""),
    ] {
      let actual = try patch(name)
      precondition(actual == expected, "\(name) got \(actual)")
    }
    let clipped = try patch("clip")
    precondition(clipped.hasSuffix("\n… 已截取前 256 KB") && !clipped.contains("\u{fffd}"))
    rejects { try patch("nul") }
    rejects { try patch("binary") }
    print("PASS real Git paths and status, binary files, UTF-16, CRLF and clipped additions")

    rejects { try ProjectReader.text(root.appendingPathComponent("link")) }
    rejects { try ProjectReader.patch(root, Change(path: "../outside.txt", status: "??")) }
    let file = child.appendingPathComponent("\u{301}file")
    precondition(ProjectReader.canBrowse(file, root: root))
    let moved = tmp.appendingPathComponent("moved")
    try fs.moveItem(at: child, to: moved)
    try fs.createSymbolicLink(at: child, withDestinationURL: moved)
    precondition(!ProjectReader.canBrowse(file, root: root))
    rejects { try ProjectReader.text(file) }
    rejects { try patch("小 目录/\u{301}file") }
    let fifo = root.appendingPathComponent("fifo")
    precondition(mkfifo(fifo.path, 0o600) == 0)
    rejects { try ProjectReader.text(fifo) }
    print("PASS links show their own destinations, stale parent paths and FIFOs are refused")
    let cancelled = Task.detached {
      withUnsafeCurrentTask { $0?.cancel() }
      return try ProjectReader.entries(root)
    }
    do {
      _ = try await cancelled.value
      preconditionFailure("cancelled directory read completed")
    } catch is CancellationError {}
    try await cancelBlockedGit(root, fifo)
    let partial = root.appendingPathComponent("partial-fifo")
    precondition(mkfifo(partial.path, 0o600) == 0)
    try await cancelBlockedGit(root, partial, afterOutput: true)
    print("PASS partial status counts, directory cancellation and Git cancellation before and after output")
    try checkRenames(tmp.appendingPathComponent("renames"))
    try checkExactPatches(tmp.appendingPathComponent("replacements"))
    try checkConflicts(tmp.appendingPathComponent("conflicts"))
    try checkSubmodule(tmp.appendingPathComponent("parent"))
  }

  static func checkDocuments(_ tmp: URL) async throws {
    let fs = FileManager.default
    let root = tmp.appendingPathComponent("documents", isDirectory: true)
    let nested = root.appendingPathComponent("报告", isDirectory: true)
    let sibling = tmp.appendingPathComponent("documents-sibling", isDirectory: true)
    for folder in [nested, sibling] {
      try fs.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    let page = nested.appendingPathComponent("实验 #1.HTML")
    let html = "<img src=\"data:image/png;base64," + String(repeating: "A", count: 489_213) + "\">\n<p>完</p>"
    try Data(html.utf8).write(to: page)
    let resolved = ProjectReader.local("报告/实验 #1.HTML", root: root)!
    let complete = try ProjectReader.document(resolved, root: root)
    let clipped = try ProjectReader.text(resolved)
    precondition(complete == html && clipped.hasSuffix("\n… 已截取前 256 KB"))

    for (ext, limit) in [("txt", 1024 * 1024), ("swift", 1024 * 1024), ("htm", 8 * 1024 * 1024)] {
      let file = root.appendingPathComponent("limit." + ext)
      try Data(repeating: UInt8(ascii: "a"), count: limit).write(to: file)
      let exact = try ProjectReader.document(file, root: root)
      precondition(exact.utf8.count == limit)
      let append = try FileHandle(forWritingTo: file)
      _ = try append.seekToEnd()
      try append.write(contentsOf: Data("a".utf8))
      try append.close()
      rejects { try ProjectReader.document(file, root: root) }
    }

    let text = root.appendingPathComponent("encoding.txt")
    for (bytes, expected) in [
      (Data(), ""), (Data([0xef, 0xbb, 0xbf]) + Data("中文".utf8), "中文"),
      ("中文".data(using: .utf16)!, "中文"), (Data([0xfe, 0xff, 0x4e, 0x2d]), "中"),
    ] {
      try bytes.write(to: text)
      let result = try ProjectReader.document(text, root: root)
      precondition(result == expected)
    }
    for bytes: [UInt8] in [[0x89, 0x50, 0x4e, 0x47], [97, 0, 98],
      [0xff, 0xfe, 97, 0, 98], [0xff, 0xfe, 97, 0, 0, 0]]
    {
      try Data(bytes).write(to: text)
      rejects { try ProjectReader.document(text, root: root) }
    }

    let pdf = nested.appendingPathComponent("分析.PDF")
    for bytes in [Data(), Data("<!DOCTYPE html>".utf8)] {
      try bytes.write(to: pdf)
      rejects { try ProjectReader.pdf(pdf, root: root) }
    }
    // Keep binary bytes intact across the reader's 256 KiB chunk boundary.
    let bytes = Data("%PDF-1.7\n".utf8) + Data(repeating: 0xff, count: 256 * 1024) + Data([0, 1])
    try bytes.write(to: pdf)
    let loaded = try ProjectReader.pdf(pdf, root: root)
    precondition(loaded == bytes)
    let handle = try FileHandle(forWritingTo: pdf)
    let limit = 32 * 1024 * 1024
    try handle.truncate(atOffset: UInt64(limit))
    let size = try ProjectReader.pdf(pdf, root: root).count
    precondition(size == limit)
    try handle.truncate(atOffset: UInt64(limit + 1))
    try handle.close()
    rejects { try ProjectReader.pdf(pdf, root: root) }
    try bytes.write(to: pdf)
    let outsidePDF = sibling.appendingPathComponent(pdf.lastPathComponent)
    try bytes.write(to: outsidePDF)
    rejects { try ProjectReader.pdf(outsidePDF, root: root) }
    let remote = URL(string: "file://example.org" + pdf.path(percentEncoded: true))!
    rejects { try ProjectReader.pdf(remote, root: root) }

    let external = sibling.appendingPathComponent("outside.txt")
    try Data("outside".utf8).write(to: external)
    rejects { try ProjectReader.document(external, root: root) }
    let escape = URL(fileURLWithPath: root.path + "/../documents-sibling/outside.txt")
    rejects { try ProjectReader.document(escape, root: root) }
    let fifo = root.appendingPathComponent("fifo")
    precondition(mkfifo(fifo.path, 0o600) == 0)
    rejects { try ProjectReader.document(fifo, root: root) }
    rejects { try ProjectReader.document(nested, root: root) }
    rejects { try ProjectReader.document(root, root: root) }
    rejects { try ProjectReader.pdf(fifo, root: root) }
    rejects { try ProjectReader.pdf(nested, root: root) }

    let cancelled = Task.detached {
      withUnsafeCurrentTask { $0?.cancel() }
      return try ProjectReader.document(resolved, root: root)
    }
    do {
      _ = try await cancelled.value
      preconditionFailure("cancelled document read completed")
    } catch is CancellationError {}
    let cancelledPDF = Task.detached {
      withUnsafeCurrentTask { $0?.cancel() }
      return try ProjectReader.pdf(pdf, root: root)
    }
    do {
      _ = try await cancelledPDF.value
      preconditionFailure("cancelled PDF read completed")
    } catch is CancellationError {}

    try fs.removeItem(at: pdf)
    try fs.createSymbolicLink(at: pdf, withDestinationURL: outsidePDF)
    rejects { try ProjectReader.pdf(pdf, root: root) }
    try fs.removeItem(at: page)
    try fs.createSymbolicLink(at: page, withDestinationURL: external)
    rejects { try ProjectReader.document(resolved, root: root) }
    try fs.removeItem(at: nested)
    try fs.createSymbolicLink(at: nested, withDestinationURL: sibling)
    try Data("outside".utf8).write(to: sibling.appendingPathComponent(page.lastPathComponent))
    rejects { try ProjectReader.document(resolved, root: root) }
    rejects { try ProjectReader.pdf(pdf, root: root) }
    print("PASS bounded text, source, HTML and PDF reads, encodings, cancellation, and stale or outside paths")
  }

  static func snapshot(_ root: URL) throws {
    _ = try ProjectReader.git(root, ["add", "-A"])
    _ = try ProjectReader.git(root, ["-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
      "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "fixture"])
  }

  static func checkConflicts(_ root: URL) throws {
    let fs = FileManager.default
    try fs.createDirectory(at: root, withIntermediateDirectories: true)
    func git(_ args: String...) throws {
      _ = try ProjectReader.git(root, ["-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
        "-c", "core.hooksPath=/dev/null"] + args)
    }
    func write(_ file: String, _ value: String) throws {
      try Data(value.utf8).write(to: root.appendingPathComponent(file))
    }
    try git("init", "--quiet")
    for file in ["both", "removed"] { try write(file, "base\n") }
    try snapshot(root)
    try git("checkout", "-qb", "incoming")
    try write("both", "incoming edit\n")
    try fs.removeItem(at: root.appendingPathComponent("removed"))
    try snapshot(root)
    try git("checkout", "-q", "-")
    for file in ["both", "removed"] { try write(file, "local edit\n") }
    try snapshot(root)
    try? git("merge", "--no-edit", "incoming") // Expected conflict exit status.
    let rows = try ProjectReader.changes(root).items
    guard let both = rows.first(where: { $0.status == "UU" }),
      let removed = rows.first(where: { $0.status == "UD" }) else { preconditionFailure("Missing conflicts") }
    let combined = try ProjectReader.patch(root, both)
    let deletion = try ProjectReader.patch(root, removed)
    for patch in [combined, deletion] {
      precondition(patch.hasPrefix("合并冲突") && !patch.contains("已暂存") && !patch.contains("未暂存"))
    }
    precondition(combined.contains("local edit") && combined.contains("incoming edit"))
    precondition(deletion.contains("删除") && deletion.components(separatedBy: "Unmerged path").count <= 2)
    try write("both", "resolved\n")
    try git("add", "--", "both")
    try write("both", "next edit\n")
    let stale = try ProjectReader.patch(root, both)
    precondition(stale.contains("刷新") && !stale.contains("next edit"))
    print("PASS single merge conflict previews, modify/delete and stale resolved entries")
  }

  static func checkExactPatches(_ root: URL) throws {
    let fs = FileManager.default
    let folder = root.appendingPathComponent("内 层")
    let leaf = ":(exclude)*", branch = "目录[1]", old = "旧文件", new = "重命名"
    func write(_ name: String, _ value: String) throws {
      try Data(value.utf8).write(to: folder.appendingPathComponent(name))
    }
    try fs.createDirectory(at: folder.appendingPathComponent(branch), withIntermediateDirectories: true)
    _ = try ProjectReader.git(root, ["init", "--quiet"])
    try write(leaf, "old file\n")
    try write(branch + "/child", "old child\n")
    let big = String(repeating: "unchanged line\n", count: 150_000)
    try write(old, big)
    try snapshot(root)

    // Replace a file with a tree and a tree with a file in one index.
    for name in [leaf, branch] { try fs.removeItem(at: folder.appendingPathComponent(name)) }
    try fs.createDirectory(at: folder.appendingPathComponent(leaf), withIntermediateDirectories: false)
    try write(leaf + "/nested", "new child\n")
    try write(branch, "new file\n")
    try write(old, big + "staged edit\n")
    _ = try ProjectReader.git(root, ["add", "-A"])
    try write(leaf + "/nested", "new child\nlater child edit\n")
    try write(branch, "new file\nlater file edit\n")
    try fs.moveItem(at: folder.appendingPathComponent(old), to: folder.appendingPathComponent(new))
    _ = try ProjectReader.git(folder, ["add", "-N", "--", new])

    for dir in [root, folder] {
      let prefix = dir == root ? "内 层/" : ""
      let rows = try ProjectReader.changes(dir).items
      func patch(_ name: String, _ status: String) throws -> String {
        guard let row = rows.first(where: { $0.path == prefix + name && $0.status == status })
        else { preconditionFailure("Missing \(status) \(prefix)\(name)") }
        return try ProjectReader.patch(dir, row)
      }
      let removed = try patch(leaf, "D ")
      let added = try patch(branch, "AM")
      let child = try patch(leaf + "/nested", "AM")
      precondition(removed.contains("-old file") && !removed.contains("child"))
      precondition(added.contains("+new file") && added.contains("+later file edit") && !added.contains("old child"))
      precondition(child.contains("+new child") && child.contains("+later child edit"))
      let edit = try patch(old, "M ")
      let moved = try patch(new, " R")
      precondition(edit.contains("+staged edit") && !edit.contains("未暂存"))
      precondition(moved.hasPrefix("未暂存") && moved.contains("100%") && moved.utf8.count < 1000)
    }
    print("PASS exact file and tree replacements, distinct staged edits and large unstaged renames")
  }

  static func checkSubmodule(_ root: URL) throws {
    let child = root.appendingPathComponent("lib project")
    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
    for dir in [root, child] { _ = try ProjectReader.git(dir, ["init", "--quiet"]) }
    try Data("tracked".utf8).write(to: child.appendingPathComponent("tracked"))
    try snapshot(child)
    let embedded = try ProjectReader.changes(root).items[0]
    precondition(embedded.status == "??" && embedded.path == "lib project/")
    do {
      _ = try ProjectReader.patch(root, embedded)
      preconditionFailure("read a nested repository as a file")
    } catch let error as Issue {
      precondition(error.localizedDescription.contains("选择仓库"))
    }
    let config = "[submodule \"lib\"]\npath = lib project\nurl = ./offline\n"
    try Data(config.utf8).write(to: root.appendingPathComponent(".gitmodules"))
    try snapshot(root)
    try Data().write(to: child.appendingPathComponent("new"))
    let dirty = try ProjectReader.changes(root).items[0]
    let patch = try ProjectReader.patch(root, dirty)
    precondition(dirty.path == "lib project" && dirty.status == " M")
    precondition(patch.contains("-dirty") || patch.contains("untracked content"))
    print("PASS embedded repository guidance and submodule with only untracked files")
  }

  static func checkRenames(_ root: URL) throws {
    let fs = FileManager.default
    let sub = root.appendingPathComponent("内 层")
    try fs.createDirectory(at: sub, withIntermediateDirectories: true)
    func git(_ args: String...) throws { _ = try ProjectReader.git(root, args) }
    func write(_ name: String, _ text: String) throws {
      try Data(text.utf8).write(to: root.appendingPathComponent(name))
    }
    try git("init", "--quiet")
    try git("config", "status.renames", "copies")
    try git("config", "diff.renames", "copies")
    let old = "old * file", new = "01 [name]\n.txt"
    let content = String(repeating: "before\n", count: 100)
    try write("00", "first")
    try write(old, String(repeating: "large\n", count: 350_000))
    try write("内 层/旧", content)
    try write("内 层/out", "leaving")
    try write("incoming", "entering")
    try write("original", "copy source\n")
    #if os(Linux)
      let invalid = Array((root.path + "/bad").utf8CString.dropLast()) + [-1, 0]
      let fd = open(invalid, O_WRONLY | O_CREAT | O_EXCL, 0o600)
      precondition(fd >= 0)
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      try handle.write(contentsOf: Data("unreadable name".utf8))
      try handle.close()
    #endif
    try snapshot(root)
    try write("00", "modified")
    for (a, b) in [(old, new), ("内 层/旧", "内 层/新"), ("内 层/out", "outside"), ("incoming", "内 层/in")] {
      try git("mv", "--", a, b)
    }
    #if os(Linux)
      precondition(rename(invalid, root.appendingPathComponent("moved").path) == 0)
    #endif
    try write("内 层/新", content + "staged\n")
    try write("copy", "copy source\n")
    try write("original", "copy source\nalso changed\n")
    try git("add", "-A")
    try write("内 层/新", content + "staged\nunstaged\n")
    try write(old, "recreated")
    let (rows, total) = try ProjectReader.changes(root)
    let large = rows[1]
    precondition(rows[0].path == "00" && large.originalPath == old && large.path == new)
    let compact = try ProjectReader.patch(root, large)
    precondition(compact.contains("100%") && compact.utf8.count < 1000)
    let replacement = try ProjectReader.patch(root, rows.first { $0.path == old }!)
    precondition(replacement == "+recreated")
    precondition(rows.contains { $0.path == "copy" && $0.status == "A " && $0.originalPath == nil })
    #if os(Linux)
      let moved = rows.first { $0.path == "moved" }!
      precondition(!moved.readable)
      rejects { try ProjectReader.patch(root, moved) }
    #endif
    let first = rows[0].id.count + 2
    let pair = first + large.id.count + 2
    for cutoff in [first + new.utf8.count + 4, pair - 1, pair] {
      let clipped = try ProjectReader.changes(root, limit: cutoff)
      precondition(clipped.total == total && clipped.items.count == (cutoff == pair ? 2 : 1))
    }
    let nested = try ProjectReader.changes(sub).items
    precondition(nested.contains { $0.path == "in" && $0.status == "A " && $0.originalPath == nil })
    precondition(nested.contains { $0.path == "out" && $0.status == "D " && $0.originalPath == nil })
    let edited = nested.first { $0.originalPath == "旧" }!
    let patch = try ProjectReader.patch(sub, edited)
    precondition(edited.path == "新" && edited.status == "RM")
    precondition(patch.contains("+staged") && patch.contains("+unstaged"))
    rejects { try ProjectReader.patch(sub, Change(path: "新", status: "R ", originalPath: "../outside")) }
    try git("add", "--", old)
    let stale = try ProjectReader.patch(root, large)
    precondition(stale.contains("刷新") && !stale.contains("recreated"))
    print("PASS staged renames, large moves, scoped edits, copies, pair limits and stale changes")
  }

  static func checkListing(_ dir: URL) async throws {
    let fs = FileManager.default
    try fs.createDirectory(at: dir, withIntermediateDirectories: true)
    func file(_ name: String) -> URL { dir.appendingPathComponent(name) }
    for name in ["File10", "File2", "项目", "remove", ".hidden"] {
      try Data().write(to: file(name))
    }
    try fs.createSymbolicLink(at: file("link"), withDestinationURL: file("File2"))
    let before = try ProjectReader.entries(dir)
    precondition(before.count == 4)
    let resolved = dir.resolvingSymlinksInPath()
    let listed = try ProjectReader.entries(resolved)
    precondition(listed.count == 4 && listed.allSatisfy { ProjectReader.canBrowse($0.url, root: resolved) })
    try fs.removeItem(at: file("remove"))
    try fs.removeItem(at: file("项目"))
    try fs.createDirectory(at: file("项目"), withIntermediateDirectories: false)
    try Data().write(to: file("File1"))
    let items = try ProjectReader.entries(dir, previous: before)
    let fresh = try ProjectReader.entries(dir)
    precondition(items.map(\.url) == fresh.map(\.url))
    precondition(items.map(\.name) == ["项目", "File1", "File2", "File10"] && items[0].directory)
    let key = BrowserRequest(root: dir, directory: dir, file: nil, revision: 0)
    var listing = BrowserPreview(request: key, entries: items)
    let hits = try await readProject { [listing] in try listing.matches("fiLE") }
    listing.filtered = ("fiLE", hits)
    precondition(listing.visible("fiLE")?.map(\.name) == ["File1", "File2", "File10"])
    precondition(listing.visible("")?.count == items.count && listing.visible("2") == nil)
    let reopened = BrowserPreview(request: key, entries: before)
    precondition(reopened.id != listing.id && reopened.visible("fiLE") == nil)
    let task = Task.detached {
      withUnsafeCurrentTask { $0?.cancel() }
      return try reopened.matches("项目")
    }
    do {
      _ = try await task.value
      preconditionFailure("cancelled search completed")
    } catch is CancellationError {}
    print("PASS refreshed directory metadata and order, cancellable search and reopened folders")
  }

  static func cancelBlockedGit(_ root: URL, _ fifo: URL, afterOutput: Bool = false) async throws {
    // Hash enough files to flush stdout but leave a partial read. Once Git
    // reaches the FIFO, no further output can arrive to finish that read.
    let files = afterOutput ? Array(repeating: "tracked.txt", count: 256) : []
    let args = ["hash-object", "--no-filters", "--"] + files + [fifo.lastPathComponent]
    let work = Task.detached { try ProjectReader.git(root, args) }
    let deadline = ContinuousClock.now + .seconds(5)
    var fd: Int32 = -1
    while fd < 0 && .now < deadline {
      fd = open(fifo.path, O_WRONLY | O_NONBLOCK)
      if fd < 0 { try await Task.sleep(for: .milliseconds(10)) }
    }
    precondition(fd >= 0, "Git did not open FIFO")
    let writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    let watchdog = Task.detached {
      try await Task.sleep(for: .seconds(5))
      try writer.close()
    }
    defer { watchdog.cancel(); try? writer.close() }
    if afterOutput { try await Task.sleep(for: .milliseconds(100)) }
    work.cancel()
    do {
      _ = try await work.value
      preconditionFailure("cancelled Git process returned a result")
    } catch is CancellationError {}
    precondition(writer.fileDescriptor >= 0, "cancellation waited for Git output")
  }
}
