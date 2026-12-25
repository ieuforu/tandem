import SwiftUI
import UniformTypeIdentifiers

@main struct ActivityTest {
  @MainActor static func main() async throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let dark = CommandLine.arguments.contains("--dark")
    app.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let fixture = root.appendingPathComponent("Samples", isDirectory: true)
    let m = Model()
    m.storage = root.appendingPathComponent("test.plist")
    let c = Chat(.codex, Session(id: "demo", title: "打磨 Tandem 的原生界面", cwd: root.path), root.path)
    c.opened = true
    c.ready = true
    c.running = true
    c.activeTurn = "t"
    c.choices = [Choice(id: "gpt-6.3-astra", name: "gpt-6.3-astra", levels: ["medium", "xhigh"])]
    c.selected = "gpt-6.3-astra"
    c.effort = "xhigh"
    c.manualEffort = true
    c.contextUsed = 178000
    c.contextMax = 1_000_000
    m.meter.limits = [WindowLimit(minutes: 300, used: 18), WindowLimit(minutes: 10080, used: 46)]
    func emit(_ item: JSON, _ started: Bool = false) {
      c.event(
        started ? "item/started" : "item/completed",
        ["threadId": "demo", "turnId": "t", "item": item], nil)
    }
    func say(_ id: String, _ text: String) {
      emit(["type": "agentMessage", "id": id, "text": text, "phase": "commentary"])
    }
    func command(
      _ id: String, _ actions: [JSON], status: String = "completed",
      command: String = "swiftc -typecheck Sources/*.swift"
    ) -> JSON {
      [
        "type": "commandExecution", "id": id, "command": command, "commandActions": actions,
        "status": status,
      ]
    }
    emit(["id": "user", "type": "userMessage", "content": [["type": "text", "text": "1:1 优化一下"]]])
    say("a", "我会按参考图的窗口尺寸和排版比例调整 Tandem，先处理图片气泡、标题栏和悬浮输入框，再对照同一段对话检查细节。")
    m.chat = c
    m.tabs = [c]
    m.selected = .codex
    UserDefaults.standard.set(-1, forKey: "Tandem.recents.visibility")
    let host = NSHostingView(
      rootView: Desk(model: m).environment(\.colorScheme, dark ? .dark : .light))
    let w = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1002, height: 820),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered, defer: false)
    w.titleVisibility = .hidden
    w.titlebarAppearsTransparent = true
    w.titlebarSeparatorStyle = .none
    w.contentView = host
    w.alphaValue = 0
    w.orderFront(nil)
    @MainActor func find(_ v: NSView) -> FeedScroll? {
      if let f = v as? FeedScroll { return f }
      for child in v.subviews { if let f = find(child) { return f } }
      return nil
    }
    try await Task.sleep(for: .milliseconds(1150))
    let feed = find(host)!
    // Start with a visible reply, then stream new items without changing
    // the active turn, composer or window size.
    func checkUpdate(_ id: String) async throws {
      for _ in 0..<50 {
        if feed.stamp == c.revision && feed.visibleIDs.contains(id) { return }
        try await Task.sleep(for: .milliseconds(20))
      }
      print("FAIL live update", id, "rendered", feed.stamp, "expected", c.revision, feed.visibleIDs)
      exit(1)
    }
    try await checkUpdate("a/t/a/0")
    func snap(_ name: String) throws {
      let v = host.superview ?? host
      v.layoutSubtreeIfNeeded()
      let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds)!
      v.cacheDisplay(in: v.bounds, to: rep)
      try rep.representation(using: .png, properties: [:])!.write(
        to: root.appendingPathComponent(name + ".png"))
      print(name, feed.y, feed.maximum, feed.visibleIDs.sorted())
    }
    func click(_ view: NSView, x: CGFloat, y: CGFloat) {
      let pt = view.convert(NSPoint(x: x, y: view.isFlipped ? y : view.bounds.height - y), to: nil)
      for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        w.sendEvent(
          NSEvent.mouseEvent(
            with: type, location: pt, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
      }
    }
    // A running shell group surrounds an imageView that expands as its
    // completion arrives. Replay delayed geometry callbacks in both orders.
    let previous = c.lines
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let fs = FileManager.default
    try fs.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? fs.removeItem(at: scratch) }
    let temp = scratch.appendingPathComponent("scroll.png")
    let bitmap = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: 128, pixelsHigh: 80, bitsPerSample: 8,
      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
      bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    NSColor.systemBlue.setFill()
    NSRect(x: 0, y: 0, width: 128, height: 80).fill()
    NSGraphicsContext.restoreGraphicsState()
    let png = bitmap.representation(using: .png, properties: [:])!
    try png.write(to: temp)
    let source = ViewedImageSource(itemID: "t/photo", path: temp.path)
    precondition(ImageReference(alt: "", path: temp.path).url(root) == nil)
    let alias = scratch.appendingPathComponent("escape.png")
    let forbidden = scratch.appendingPathComponent("nested")
    try fs.createDirectory(at: forbidden, withIntermediateDirectories: true)
    let link = forbidden.appendingPathComponent("escape.png")
    try png.write(to: alias)
    try fs.createSymbolicLink(at: link, withDestinationURL: alias)
    let escape = ViewedImageSource(itemID: "t/escape", path: link.path)
    precondition((try? escape.read(project: root.path, temporary: forbidden)) == nil)
    let other = ViewedImageSource(itemID: "t/other", path: "https://example.invalid/a.png")
    precondition((try? other.read(project: root.path)) == nil)
    let encoded = ViewedImageSource(itemID: "t/url", path: temp.absoluteString)
    precondition((try? encoded.read(project: root.path)) == png)
    let bad = ViewedImageSource(itemID: "t/bad", path: alias.path)
    try Data("invalid".utf8).write(to: alias)
    do {
      _ = try await bad.load(project: root.path)
      preconditionFailure("decoded non-image")
    } catch ViewedImageSource.Failure.invalid {}
    let oversized = try FileHandle(forWritingTo: alias)
    try oversized.truncate(atOffset: 32_000_000)
    try oversized.close()
    do {
      _ = try bad.read(project: root.path)
      preconditionFailure("read oversized file")
    } catch ViewedImageSource.Failure.large {}
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let input = MessageView()
    let draft = Chat(.codex, nil, root.path)
    input.chat = draft
    func copiedFile() -> NSPasteboardItem {
      let item = NSPasteboardItem()
      item.setString(temp.absoluteString, forType: .fileURL)
      item.setData(NSWorkspace.shared.icon(for: .png).tiffRepresentation!, forType: .tiff)
      return item
    }
    board.writeObjects([copiedFile(), copiedFile()])
    precondition(input.attach(board) && draft.photos.count == 2)
    board.clearContents()
    board.setData(png, forType: .png)
    precondition(input.attach(board) && draft.photos.count == 3)
    for photo in draft.photos {
      let rep = NSBitmapImageRep(data: photo.data)!
      precondition(rep.pixelsWide == 128 && rep.pixelsHigh == 80)
    }
    board.clearContents()
    board.setString("text", forType: .string)
    precondition(!input.attach(board))
    print("PASS file paste over generic icons, multiple files, PNG and plain text")
    emit(command("reading", [["type": "read", "path": "Test.swift"]]))
    for i in 0..<10 { emit(command("initial-\(i)", [["type": "unknown"]])) }
    emit(command("pending", [], status: "inProgress", command: "set -e; ./job"), true)
    let item: JSON = ["id": "photo", "type": "imageView", "path": temp.path]
    emit(item, true)
    try await checkUpdate("m/t/photo")
    try await Task.sleep(for: .milliseconds(100))
    let row = feed.documentView!.subviews.max { $0.frame.minY < $1.frame.minY }!
    let small = row.frame.height
    precondition(small < 35 && ThumbnailStore.lookup(source.key(root.path)) == nil)
    emit(item)
    emit(command("next", [["type": "unknown"]]))
    try await checkUpdate("m/t/next")
    for _ in 0..<60 {
      if ThumbnailStore.lookup(source.key(root.path)) != nil { break }
      try await Task.sleep(for: .milliseconds(20))
    }
    let large = row.frame.height
    precondition(large > small + 75)
    precondition(ThumbnailStore.lookup(source.key(root.path)) != nil)
    for stale in [[small, large], [large, small]] {
      for h in stale { feed.sizeChanged("m/t/photo", h) }
      try await Task.sleep(for: .milliseconds(90))
      host.layoutSubtreeIfNeeded()
      let rows = feed.documentView!.subviews.sorted { $0.frame.minY < $1.frame.minY }
      for entry in rows {
        precondition(abs(entry.frame.height - ceil(entry.intrinsicContentSize.height)) < 1)
      }
      for (a, b) in zip(rows, rows.dropFirst()) {
        precondition(a.frame.maxY < b.frame.minY)
      }
      precondition(row.frame.height == large)
    }
    try snap("live-image")
    try fs.removeItem(at: temp)
    let cached = try await source.load(project: root.path)
    precondition(cached.size.width == 128)
    let fresh = ViewedImageSource(itemID: "t/new", path: temp.path)
    precondition(ThumbnailStore.lookup(fresh.key(root.path)) == nil)
    // Test the real button and preview sheet even after the temporary file is gone.
    click(row, x: 60, y: 58)
    try await Task.sleep(for: .milliseconds(520))
    guard let sheet = w.attachedSheet else {
      print("FAIL thumbnail click")
      exit(33)
    }
    let panel = sheet.contentView!
    let rep = panel.bitmapImageRepForCachingDisplay(in: panel.bounds)!
    panel.cacheDisplay(in: panel.bounds, to: rep)
    try rep.representation(using: .png, properties: [:])!.write(
      to: root.appendingPathComponent("preview.png"))
    sheet.sendEvent(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: sheet.windowNumber, context: nil, characters: "\u{1b}",
        charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!)
    try await Task.sleep(for: .milliseconds(500))
    precondition(w.attachedSheet == nil)
    print("PASS live image height", small, large, "late callbacks, temp scope, preview, Escape")
    emit(["id": "new", "type": "imageView", "path": temp.path])
    try await checkUpdate("m/t/new")
    try await Task.sleep(for: .milliseconds(200))
    let retry = feed.documentView!.subviews.max { $0.frame.minY < $1.frame.minY }!
    precondition(ThumbnailStore.lookup(fresh.key(root.path)) == nil)
    try png.write(to: temp)
    click(retry, x: 60, y: 58)
    try await Task.sleep(for: .milliseconds(420))
    precondition(ThumbnailStore.lookup(fresh.key(root.path)) != nil)
    print("PASS missing file retry and path reuse")
    c.lines = previous
    try await checkUpdate("a/t/a/0")
    let marker = #"::browser-complete{title="Checked the live transcript"}"#
    precondition(Line(kind: .user, text: marker).browserCompletionTitle == nil)
    precondition(Line(kind: .tool, text: marker).browserCompletionTitle == nil)
    precondition(Line(kind: .agent, text: marker + " more").browserCompletionTitle == nil)
    precondition(Line(kind: .agent, text: "Example " + marker).browserCompletionTitle == nil)
    say("marker", marker)
    try await checkUpdate("ui/t/marker")
    precondition(c.lines.last?.browserCompletionTitle == "Checked the live transcript")
    precondition(c.lines.last?.text == marker)
    let reads: [JSON] = ["Desk", "Timeline", "Transcript", "Workspace", "Panels", "Selection"].map {
      ["type": "read", "path": "Sources/" + $0 + ".swift", "name": $0 + ".swift"]
    }
    let testCommand = command("read", reads + [reads[0]], command: "cat Sources/*.swift")
    emit(testCommand)
    try await checkUpdate("m/t/read")
    emit(testCommand)
    for i in 0..<4 { emit(command("cmd\(i)", [["type": "unknown"]])) }
    say("b", "我把聊天页改成默认收起侧栏。右上角只留 Activity 和 Files，Diff 收进 Files 面板，权限状态依然保留。")
    try await checkUpdate("a/t/b/0")
    emit(
      command(
        "more",
        reads + [
          ["type": "search", "query": "sidebar"], ["type": "listFiles", "path": "Sources"],
        ], command: "rg sidebar Sources"))
    let fm = FileManager.default
    if !fm.fileExists(atPath: fixture.path) {
      try fm.createDirectory(at: fixture, withIntermediateDirectories: true)
    }
    let samples = try fm.contentsOfDirectory(at: fixture, includingPropertiesForKeys: nil).filter {
      $0.pathExtension == "png"
    }.sorted { $0.path < $1.path }
    if samples.isEmpty {
      let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 128, pixelsHigh: 80, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0)!
      try rep.representation(using: .png, properties: [:])!.write(
        to: fixture.appendingPathComponent("test.png"))
    }
    for i in 0..<7 {
      let file =
        samples.isEmpty ? fixture.appendingPathComponent("test.png") : samples[i % samples.count]
      emit(["type": "imageView", "id": "image-\(i)", "path": file.path])
    }
    try await checkUpdate("m/t/image-0")
    say("c", "缩略图和气泡现在合计约 132 点，参考图是 134 点。同样大小的窗口里已经能直接看到代码。接下来验证双击选词和引用。")
    let changes: [[String: Any]] = [
      [
        "kind": ["type": "update"], "path": "Selection.swift",
        "diff": "--- a\n+++ b\n@@ -1,1 +1,2 @@\n-old\n+new\n+++ example\n",
      ],
      [
        "kind": ["type": "add"], "path": "Example.swift",
        "diff": "import Foundation\nstruct Demo {}\n",
      ],
    ]
    emit(["type": "fileChange", "id": "patch", "status": "completed", "changes": changes])
    let mixed = command(
      "check", [["type": "search", "query": "selectionRange"]], command: "rg selectionRange Sources"
    )
    emit(mixed)
    let live = command("live", [], status: "inProgress")
    emit(live, true)
    let delta: JSON = [
      "threadId": "demo", "turnId": "t", "itemId": "live",
      "delta": "Example.swift:9: error: missing value",
    ]
    c.event("item/commandExecution/outputDelta", delta, nil)
    c.flushText()
    let groups = RunGroup.group(c.lines).filter { $0.rows[0].kind == .tool }
    precondition(groups.count == 5)
    let digests = groups.map { ActivityDigest($0.rows, running: true) }
    precondition(digests[0].title == "读取了 6 个文件，执行了 4 条命令")
    precondition(digests[1].title.contains("搜索了 1 次") && digests[1].title.contains("目录"))
    precondition(digests[2].images.count == 7)
    precondition(digests[3].additions == 4 && digests[3].deletions == 1)
    precondition(digests[4].live == "正在运行 swiftc…" && !digests[4].title.contains("执行了"))
    let history = HistoryPage([
      ["id": "prev", "status": "completed", "items": [testCommand, mixed]]
    ])
    let firstRead = groups[0].rows[0]
    precondition(history.lines[0].activity == firstRead.activity)
    precondition(RunGroup.group(history.lines + [firstRead]).count == 2)
    let acp = Chat(.agy, nil, root.path)
    func sendACP(_ info: JSON) { acp.event("session/update", ["update": info], nil) }
    sendACP([
      "sessionUpdate": "tool_call", "toolCallId": "id", "title": "read", "kind": "read",
      "status": "in_progress",
    ])
    sendACP([
      "sessionUpdate": "tool_call_update", "toolCallId": "id", "status": "completed",
      "locations": [["path": "a.swift"]],
    ])
    precondition(ActivityDigest(acp.lines, running: true).title == "读取了 1 个文件")
    print("PASS action counts, duplicate items, image paths, diffs, history, turn boundaries, ACP")
    try await checkUpdate("m/t/check")
    try await Task.sleep(for: .milliseconds(350))
    precondition(!feed.visibleIDs.contains("phase"))
    try snap("progress")
    let gallery = feed.documentView!.subviews.first {
      $0.frame.height > 95 && $0.frame.height < 125
    }!
    let height = gallery.frame.height
    click(gallery, x: 60, y: 8)
    try await Task.sleep(for: .milliseconds(310))
    print("gallery collapse", height, gallery.frame.height)
    precondition(gallery.frame.height < height)
    click(gallery, x: 60, y: 8)
    try await Task.sleep(for: .milliseconds(330))
    precondition(gallery.frame.height == height)
    var failed = command("live", [], status: "failed")
    failed["exitCode"] = 1
    emit(failed)
    emit(command("declined", [], status: "declined"))
    let terminal = ActivityDigest(Array(c.lines.suffix(3)), running: true)
    precondition(terminal.live == nil && terminal.failures == 1 && terminal.declined == 1)
    precondition(c.lines.dropLast().last!.text.contains("missing value"))
    try await checkUpdate("phase")
    print("PASS incremental tool, commentary, image and completion updates in one turn")
    c.event(
      "turn/completed",
      ["threadId": "demo", "turn": ["id": "t", "status": "completed", "durationMs": 45678]], nil)
    try await Task.sleep(for: .milliseconds(350))
    precondition(!feed.visibleIDs.contains("phase") && ReplyState.current(c) == .done)
    try snap("finished")
    let endY = feed.maximum
    try await Task.sleep(for: .milliseconds(1900))
    precondition(feed.maximum == endY && !feed.visibleIDs.contains("phase"))
    try snap("settled")
    let last = feed.documentView!.subviews.filter { $0.frame.height >= 16 && $0.frame.height < 30 }
      .max { $0.frame.minY < $1.frame.minY }!
    let before = last.frame.height
    click(last, x: 40, y: 8)
    try await Task.sleep(for: .milliseconds(350))
    print("expand", before, last.frame.height)
    precondition(last.frame.height > before)
    try snap("details")
    let folded = last.frame.height
    click(last, x: 48, y: 61)
    try await Task.sleep(for: .milliseconds(350))
    try snap("output")
    precondition(last.frame.height > folded)
    w.setContentSize(NSSize(width: 760, height: 540))
    try await Task.sleep(for: .milliseconds(420))
    try snap("narrow")
    print(
      "PASS live activity, gallery collapse, completion, failures, row expansion and raw output")
    w.orderOut(nil)
  }
}
