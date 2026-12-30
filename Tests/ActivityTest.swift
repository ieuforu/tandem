import SwiftUI
import UniformTypeIdentifiers

@main struct ActivityTest {
  @MainActor static func checkSessionActivity() {
    let chat = Chat(.codex, Session(id: "sidebar", title: "侧栏", cwd: "/tmp"), "/tmp")
    defer { chat.close() }
    func item(_ id: String, _ type: String, _ fields: JSON = [:], done: Bool = false) {
      var row = fields
      row["type"] = type
      row["id"] = id
      chat.event(done ? "item/completed" : "item/started",
        ["threadId": "sidebar", "turnId": "one", "item": row], nil)
    }
    func check(_ icon: String) {
      precondition(SessionActivity.current(chat)?.icon == icon, "Expected " + icon)
      precondition(NSImage(systemSymbolName: icon, accessibilityDescription: nil) != nil)
    }
    chat.running = true
    check("ellipsis")
    chat.activeTurn = "one"
    item("comment", "agentMessage", ["text": "先检查"])
    check("text.bubble")
    item("marker", "agentMessage", ["text": #"::browser-complete{title="Checked the window"}"#], done: true)
    check("ellipsis")
    item("run", "commandExecution", ["command": "bash private-argument"])
    check("terminal")
    precondition(SessionActivity.current(chat)?.label == "正在运行 bash")
    item("read", "commandExecution", ["commandActions": [["type": "read", "path": "File.swift"]]])
    check("doc.text")
    item("read", "commandExecution", done: true)
    check("terminal")
    item("run", "commandExecution", done: true)
    check("ellipsis")
    item("search", "commandExecution", ["commandActions": [["type": "search", "query": "main"]]])
    check("magnifyingglass")
    item("web", "webSearch")
    check("globe")
    item("edit", "fileChange")
    check("square.and.pencil")
    item("photo", "imageGeneration")
    check("photo.badge.plus")
    item("compact", "contextCompaction")
    check("arrow.down.right.and.arrow.up.left")
    item("ui", "dynamicToolCall", ["namespace": "cua_repl", "tool": "js"])
    check("cursorarrow")
    chat.stopping = true
    check("stop.circle")
    chat.stopping = false
    chat.activeTurn = "two"
    check("ellipsis")
    chat.running = false
    precondition(SessionActivity.current(chat) == nil)
    print("PASS sidebar activity, parallel completion, reply, stop and turn isolation")
  }
  @MainActor static func waitForImages(_ chat: Chat) async throws {
    for _ in 0..<500 where chat.importingImages { try await Task.sleep(for: .milliseconds(10)) }
    guard !chat.importingImages else { throw Issue("Image import did not finish") }
  }
  @MainActor static func checkComposerSelection(_ folder: URL, png: Data) async throws {
    let model = Model()
    model.storage = folder.appendingPathComponent("input.plist")
    let a = Chat(.codex, nil, folder.path), b = Chat(.codex, nil, folder.path)
    a.workspace = model
    b.workspace = model
    model.chat = a
    a.draft = "之前的草稿"
    b.draft = "另一个草稿"
    let board = NSPasteboard.withUniqueName()
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 80),
      styleMask: .borderless, backing: .buffered, defer: false)
    defer { window.orderOut(nil); board.releaseGlobally(); a.close(); b.close() }
    board.setData(png, forType: .png)
    let input = MessageView(frame: window.contentView!.bounds)
    input.chat = a
    input.syncDraft(a.draft)
    var sends = 0
    input.send = { sends += 1 }
    window.contentView = input
    window.alphaValue = 0
    window.orderFront(nil)
    precondition(window.makeFirstResponder(input))
    func key(_ flags: NSEvent.ModifierFlags) -> NSEvent {
      NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: "\r",
        charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
    }
    precondition(input.performKeyEquivalent(with: key(.command)) && sends == 1)
    // Selection changes synchronously, before AppKit hides the previous page.
    model.chat = b
    precondition(window.firstResponder === input && !input.isHiddenOrHasHiddenAncestor)
    precondition(!input.performKeyEquivalent(with: key(.command)))
    input.keyDown(with: key([]))
    input.keyDown(with: key(.command))
    precondition(sends == 1 && a.draft == "之前的草稿" && b.draft == "另一个草稿")
    precondition(!input.attach(board) && !a.importingImages)
    model.chat = a
    model.setWorkspaceSuspended(true)
    precondition(!input.performKeyEquivalent(with: key(.command)) && !input.attach(board))
    model.setWorkspaceSuspended(false)
    precondition(input.attach(board) && a.importingImages)
    model.chat = b
    try await waitForImages(a)
    precondition(a.photos.count == 1 && b.photos.isEmpty)
    print("PASS switching conversations rejects stale editor input and preserves queued images")
  }
  @MainActor static func checkScreenshots(_ folder: URL, other: Data) async throws {
    // 8 × 4, 144 DPI, four colors, one translucent row and a private PNG comment.
    let source = Data(base64Encoded:
      "iVBORw0KGgoAAAANSUhEUgAAAAgAAAAECAYAAACzzX7wAAAAG3RFWHRDb21tZW50AFBSSVZBVEUudGFuZGVtLnRlc3Q0UdZx"
      + "AAAACXBIWXMAABYlAAAWJQFJUiTwAAAAJ0lEQVR4nH3MIRIAIBDDwC3Dx3l5sWAuLiJJqYf8auMYSDsf1lTDBZNXB4W5QtnMAAAAAElFTkSuQmCC")!
    try await checkComposerSelection(folder, png: source)
    let marker = Data("PRIVATE.tandem.test".utf8)
    let original = NSBitmapImageRep(data: source)!
    let board = NSPasteboard.withUniqueName()
    let chat = Chat(.codex, nil, folder.path)
    defer { board.releaseGlobally(); chat.close() }
    let input = MessageView()
    input.chat = chat
    let url = folder.appendingPathComponent("sample.PNG")
    try source.write(to: url)
    precondition(ComposerImages.files([url]).add(to: chat))
    precondition(chat.importingImages && chat.photos.isEmpty)
    try await waitForImages(chat)
    board.setData(source, forType: .png)
    let stale = ComposerImages(from: board)!
    board.clearContents()
    board.setData(other, forType: .png)
    precondition(!stale.add(to: chat) && chat.photos.count == 1)
    board.clearContents()
    board.setData(source, forType: .png)
    precondition(input.attach(board))
    // Changing the pasteboard after paste must not affect the batch
    // already in the queue, even if the editor changes conversations.
    board.clearContents()
    board.setData(other, forType: .png)
    let next = Chat(.codex, nil, folder.path)
    defer { next.close() }
    input.chat = next
    let renamed = folder.appendingPathComponent("copy.jpg")
    try source.write(to: renamed)
    precondition(ComposerImages.files([renamed]).add(to: chat))
    try await waitForImages(chat)
    precondition(next.photos.isEmpty && chat.photos.count == 3 && chat.error.isEmpty && chat.imageImportError.isEmpty)
    input.chat = chat
    for photo in chat.photos {
      precondition(source.range(of: marker) != nil && photo.data.range(of: marker) == nil)
      let result = NSBitmapImageRep(data: photo.data)!
      precondition(result.pixelsWide == 8 && result.pixelsHigh == 4)
      precondition(abs(result.size.width - original.size.width) < 0.05)
      for (x, y) in [(0, 0), (6, 0), (0, 1), (6, 2), (0, 3)] {
        let a = original.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
        let b = result.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
        precondition(abs(a.redComponent - b.redComponent) < 0.03 && abs(a.greenComponent - b.greenComponent) < 0.03
          && abs(a.blueComponent - b.blueComponent) < 0.03 && abs(a.alphaComponent - b.alphaComponent) < 0.01)
      }
    }
    func item(_ data: Data, _ type: NSPasteboard.PasteboardType) -> NSPasteboardItem {
      let item = NSPasteboardItem()
      item.setData(data, forType: type)
      return item
    }
    let tiff = NSImage(data: other)!.tiffRepresentation!
    board.clearContents()
    precondition(board.writeObjects([item(tiff, .tiff), item(source, .png)]))
    precondition(input.attach(board))
    try await waitForImages(chat)
    precondition(chat.photos.count == 5)
    precondition(chat.photos.suffix(2).map { NSBitmapImageRep(data: $0.data)!.pixelsWide } == [128, 8])
    let ids = chat.photos.map(\.id)
    // A second export to the selected path can finish while a previous
    // paste is decoding. Never attach the replacement to a hidden draft.
    for (name, initial, replacement) in [
      ("export.png", source, other), ("export.tiff", tiff, NSImage(data: source)!.tiffRepresentation!),
    ] {
      let file = folder.appendingPathComponent(name)
      try initial.write(to: file)
      let batch = ComposerImages.files([url, file])
      guard case .selection(let selection) = batch else { throw Issue("Missing file selection") }
      var failure: Error?
      chat.enqueueImageImport {
        _ = await selection.versions()
        do { try replacement.write(to: file, options: .atomic) } catch { failure = error }
      }
      input.chat = chat
      precondition(batch.add(to: chat, via: input))
      input.chat = next
      try await waitForImages(chat)
      if let failure { throw failure }
      precondition(chat.photos.map(\.id) == ids && next.photos.isEmpty && chat.imageImportError.contains(name))
    }
    input.chat = chat
    print("PASS replaced files reject the entire queued paste after switching conversations")
    let incomplete = source.dropLast(12)
    for name in ["incomplete.png", "incomplete.jpg"] {
      let cut = folder.appendingPathComponent(name)
      try incomplete.write(to: cut)
      precondition(ComposerImages.files([url, cut]).add(to: chat))
      try await waitForImages(chat)
      precondition(chat.photos.map(\.id) == ids && chat.imageImportError.contains(name) && chat.error.isEmpty)
    }
    board.clearContents()
    precondition(board.writeObjects([item(tiff, .tiff), item(incomplete, .tiff)]))
    precondition(input.attach(board))
    try await waitForImages(chat)
    precondition(chat.photos.map(\.id) == ids)
    precondition(chat.imageImportError.contains("剪贴板") && chat.error.isEmpty)
    precondition(ComposerImages.files([url, url]).add(to: chat))
    chat.cancelImageImports()
    precondition(!chat.importingImages && chat.photos.map(\.id) == ids)
    board.clearContents()
    board.setData(other, forType: .png)
    precondition(input.attach(board))
    board.clearContents()
    board.setData(source, forType: .png)
    precondition(input.attach(board))
    try await waitForImages(chat)
    precondition(chat.photos.count == 7 && chat.photos.suffix(2).map { NSBitmapImageRep(data: $0.data)!.pixelsWide } == [128, 8])
    print("PASS PNG resolution, metadata removal, mixed order and renamed or mislabeled truncated images")
    print("PASS pasteboard snapshots, editor rebinding, cancellation and ordered consecutive pastes")
  }
  @MainActor static func checkNotificationClick(_ root: URL) async throws {
    final class TestWindow: NSWindow {
      var preview: NSWindow?
      override var attachedSheet: NSWindow? { preview }
    }
    let model = Model()
    model.storage = root.appendingPathComponent("notification.plist")
    let window = TestWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
    model.workspaceWindow = window
    let current = Chat(.codex, nil, root.path)
    let target = Chat(.codex, Session(id: "finished", title: "测试", cwd: root.path), root.path)
    current.draft = "保留草稿"
    target.opened = true
    target.ready = true
    model.tabs = [current, target]
    model.chat = current
    let store = RecentStore()
    store.start(model, network: false)
    store.completionAlerts.owner = store
    defer { store.stop(); model.pendingSave?.cancel(); current.close(); target.close() }
    let note = RecentStore.Notice(chatID: target.id, title: target.title, result: TurnResult(status: "completed"))
    let request = CompletionAlerts.request(note, foreground: false)!
    let info = request.content.userInfo as! [String: String]
    let id = UUID(uuidString: info["chat"]!)!
    for compacting in [true, false] {
      model.chat = current
      target.automaticCompaction = compacting
      target.running = true
      target.activeTurn = compacting ? "maintenance" : "next"
      precondition(store.canNotify(id) == compacting)
      let turn = target.activeTurn
      var raised = false
      store.completionAlerts.presentWorkspace = { raised = $0 === window && model.chat === target }
      store.completionAlerts.receive(info)
      guard raised, model.chat === target, current.draft == "保留草稿",
        target.running, target.activeTurn == turn, target.automaticCompaction == compacting
      else { throw Issue("Notification lost the session or interrupted its active turn: " + turn) }
      target.running = false
      target.automaticCompaction = false
      target.activeTurn = ""
    }
    // Post the actual end-sheet notification without making a test window visible.
    for compacting in [true, false] {
      model.chat = current
      window.preview = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
      var raised = false
      store.completionAlerts.presentWorkspace = { _ in raised = true }
      store.completionAlerts.receive(info)
      precondition(!raised && model.chat === current)
      target.automaticCompaction = compacting
      target.running = true
      target.running = false
      target.automaticCompaction = false
      window.preview = nil
      NotificationCenter.default.post(name: NSWindow.didEndSheetNotification, object: window)
      await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
      guard raised == compacting, model.chat === (compacting ? target : current)
      else { throw Issue("Deferred notification confused a new turn with compaction") }
    }
    model.chat = current
    model.previousLoginTabs.insert(target.id)
    store.completionAlerts.presentWorkspace = { _ in preconditionFailure("Opened a previous account") }
    store.completionAlerts.receive(info)
    precondition(model.chat === current && !window.isVisible)
    print("PASS notification selects the session during compaction and a later turn without interrupting work")
  }

  // Use this executable as a read-only app-server in the fixture HOME.
  static func notificationPeer() throws {
    while let line = readLine() {
      let packet = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! JSON
      guard let id = packet["id"] else { continue }
      let reply: JSON
      switch packet.str("method") {
      case "initialize": reply = ["userAgent": "tandem/0.180.0"]
      case "account/read": reply = ["userId": "fixture"]
      default: throw Issue("Unexpected request in notification test")
      }
      var data = try JSONSerialization.data(withJSONObject: ["id": id, "result": reply])
      data.append(10)
      FileHandle.standardOutput.write(data)
    }
  }

  @MainActor static func checkLaunchNotification(_ root: URL) async throws {
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    guard !SharedCodexHost.enabled, try AgentExecutable.find(.codex).url.resolvingSymlinksInPath() == executable,
      NSHomeDirectory() == root.appendingPathComponent("home").resolvingSymlinksInPath().path else { throw Issue("Expected isolated HOME and peer") }
    let thread = UUID().uuidString.lowercased(), scope = RecentStore.identity(["userId": "fixture"])
    let model = Model()
    model.storage = root.appendingPathComponent("launch.plist")
    let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
    model.workspaceWindow = window
    let current = Chat(.codex, nil, root.path)
    current.draft = "保留"
    let restored = Chat(.codex, Session(id: thread, title: "同名", cwd: root.path), root.path)
    restored.opened = true
    restored.ready = true
    model.tabs = [current, restored]
    model.chat = current
    let note = RecentStore.Notice(chatID: UUID(), title: "  同名\n   会话 ", result: TurnResult(status: "completed"))
    let key = "Tandem.notificationSessionTitle"
    UserDefaults.standard.removeObject(forKey: key)
    let request = CompletionAlerts.request(note, foreground: false, destination: (thread, scope))!
    let info = request.content.userInfo as! [String: String]
    precondition(request.content.body == "点击返回对应会话" && !info.values.contains(note.title))
    UserDefaults.standard.set(true, forKey: key)
    precondition(CompletionAlerts.request(note, foreground: false)?.content.body == "同名 会话")
    for title in [" \n  ", String(repeating: "测", count: 41)] {
      let example = RecentStore.Notice(chatID: UUID(), title: title, result: TurnResult(status: "failed"))
      let body = CompletionAlerts.request(example, foreground: false)?.content.body
      precondition(body == (title.count > 40 ? String(title.prefix(39)) + "…" : "点击返回对应会话"))
    }
    UserDefaults.standard.removeObject(forKey: key)
    model.launchNotification.send(info)
    var calls = 0, presented = 0
    let store = RecentStore { _, params, _ in
      guard let ids = params["includedThreadIds"] as? [String] else {
        try await Task.sleep(for: .milliseconds(30))
        return ["data": [JSON]()]
      }
      precondition(ids == [thread] && params["currentAccountOnly"] as? Bool == true
        && params["archived"] as? Bool == false && params["limit"] as? Int == 1)
      calls += 1
      let call = calls
      if call == 2 { return ["data": [["id": UUID().uuidString, "name": "同名"]]] }
      if call == 3 { try? await Task.sleep(for: .milliseconds(80)) }
      return ["data": [["id": thread, "name": "同名", "cwd": root.path]]]
    }
    store.completionAlerts.presentWorkspace = { win in
      precondition(win === window && model.chat?.sessionID == thread)
      presented += 1
    }
    store.start(model, network: true)
    defer {
      store.stop()
      model.pendingSave?.cancel()
      model.tabs.forEach { $0.close() }
    }
    func wait(_ ready: () -> Bool) async throws {
      for _ in 0..<200 where !ready() { try await Task.sleep(for: .milliseconds(10)) }
      guard ready() else { throw Issue(store.failure ?? "Notification timed out") }
    }
    try await wait { presented == 1 }
    precondition(model.chat === restored && model.tabs.count == 2 && model.launchNotification.value == nil)
    model.chat = current
    var other = info
    other["scope"] = "wrong"
    store.completionAlerts.receive(other)
    try await Task.sleep(for: .milliseconds(30))
    precondition(calls == 1 && presented == 1)
    store.completionAlerts.receive(info)
    try await wait { calls == 2 }
    precondition(model.chat === current && presented == 1)
    store.completionAlerts.receive(info)
    try await wait { calls == 3 }
    model.chat = restored
    model.chat = current
    try await Task.sleep(for: .milliseconds(110))
    precondition(model.chat === current && presented == 1)
    restored.close()
    model.tabs = [current]
    store.completionAlerts.receive(info)
    try await wait { presented == 2 }
    precondition(model.chat !== restored && model.chat?.sessionID == thread && model.tabs.count == 2)
    precondition(current.draft == "保留" && !window.isVisible)
    print("PASS cold click, scoped lookup, wrong row/account, selection changes, closed tab, title privacy")
  }

  @MainActor static func main() async throws {
    if CommandLine.arguments.dropFirst().first == "app-server" { try notificationPeer(); return }
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    try await checkNotificationClick(root)
    if CommandLine.arguments.contains("--notifications") { try await checkLaunchNotification(root); return }
    try await ActivityFilterChecks.run()
    checkSessionActivity()
    let dark = CommandLine.arguments.contains("--dark")
    app.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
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
    let index = RecentStore()
    let host = NSHostingView(
      rootView: Desk(model: m, index: index).environment(\.colorScheme, dark ? .dark : .light))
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
    let focusField = editor(host)!
    w.makeFirstResponder(focusField)
    focusField.releaseFocus(at: focusField.convert(NSPoint(x: 4, y: 5), to: nil))
    precondition(w.firstResponder === focusField)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      app.sendEvent(NSEvent.mouseEvent(with: type, location: NSPoint(x: 100, y: 350),
        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
    }
    precondition(w.firstResponder !== focusField)
    print("PASS composer focus inside and outside")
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
      let w = view.window!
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
    try await checkScreenshots(scratch, other: png)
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
    func copiedFile(_ url: URL? = nil) -> NSPasteboardItem {
      let item = NSPasteboardItem()
      item.setString((url ?? temp).absoluteString, forType: .fileURL)
      item.setData(NSWorkspace.shared.icon(for: .png).tiffRepresentation!, forType: .tiff)
      return item
    }
    board.writeObjects([copiedFile(), copiedFile()])
    precondition(input.attach(board))
    try await waitForImages(draft)
    precondition(draft.photos.count == 2)
    board.clearContents()
    board.setData(png, forType: .png)
    precondition(input.attach(board))
    try await waitForImages(draft)
    precondition(draft.photos.count == 3)
    for photo in draft.photos {
      let rep = NSBitmapImageRep(data: photo.data)!
      precondition(rep.pixelsWide == 128 && rep.pixelsHigh == 80)
    }
    board.clearContents()
    board.setString("text", forType: .string)
    precondition(!input.attach(board))
    input.isRichText = false
    input.updateDragTypeRegistration()
    precondition(input.registeredDraggedTypes.contains(.fileURL) && input.registeredDraggedTypes.contains(.png))
    let beforeMixed = draft.photos.map(\.id)
    func copiedBitmap(_ data: Data) -> NSPasteboardItem {
      let item = NSPasteboardItem()
      item.setData(data, forType: .png)
      item.setString("图像的备用文字", forType: .string)
      return item
    }
    for textFirst in [true, false] {
      let text = NSPasteboardItem()
      text.setString("独立文字", forType: .string)
      let image = copiedBitmap(png)
      board.clearContents()
      precondition(board.writeObjects(textFirst ? [text, image] : [image, text]))
      precondition(ComposerImages(from: board) == nil && !input.attach(board))
      precondition(draft.photos.map(\.id) == beforeMixed && draft.error.isEmpty && draft.imageImportError.isEmpty)
    }
    // Text on a damaged image item must not turn a failed batch into
    // a text paste, even when a different image can be decoded.
    board.clearContents()
    precondition(board.writeObjects([copiedBitmap(png), copiedBitmap(Data([0, 1, 2]))]))
    precondition(input.attach(board))
    try await waitForImages(draft)
    precondition(draft.photos.map(\.id) == beforeMixed)
    precondition(draft.imageImportError.contains("剪贴板") && draft.error.isEmpty)
    board.clearContents()
    precondition(board.writeObjects([copiedBitmap(png)]))
    precondition(input.attach(board))
    try await waitForImages(draft)
    precondition(draft.imageImportError.isEmpty && draft.photos.count == beforeMixed.count + 1)
    let existing = draft.photos.map(\.id)
    print("PASS separate text items fall back to native paste and corrupt images reject the entire batch")
    let document = scratch.appendingPathComponent("notes.txt")
    try Data("text".utf8).write(to: document)
    board.clearContents()
    board.writeObjects([copiedFile(), copiedFile(document)])
    precondition(ComposerImages(from: board) == nil && !input.attach(board))
    precondition(draft.photos.map(\.id) == existing && draft.imageImportError.isEmpty && draft.error.isEmpty)
    // A file disappearing between dragEntered and the drop must not leave
    // half a batch in the draft or affect the text selection.
    let removed = scratch.appendingPathComponent("removed.png")
    try png.write(to: removed)
    board.clearContents()
    board.writeObjects([copiedFile(), copiedFile(removed)])
    let drop = ComposerImages(from: board)!
    try fs.removeItem(at: removed)
    input.insertText("说明", replacementRange: NSRange(location: 0, length: 0))
    input.setSelectedRange(NSRange(location: 0, length: 1))
    precondition(drop.add(to: draft))
    try await waitForImages(draft)
    precondition(draft.imageImportError.contains("removed.png"))
    precondition(draft.photos.map(\.id) == existing && draft.draft == "说明")
    precondition(ComposerImages.files([temp, temp]).add(to: draft))
    try await waitForImages(draft)
    precondition(draft.imageImportError.isEmpty && draft.error.isEmpty)
    precondition(draft.photos.count == existing.count + 2 && Set(draft.photos.map(\.id)).count == draft.photos.count)
    draft.error = "连接已断开"
    precondition(drop.add(to: draft, via: input))
    try await waitForImages(draft)
    precondition(draft.imageImportError.contains("removed.png"))
    precondition(draft.error == "连接已断开" && !draft.ready && !draft.running)
    precondition(ComposerImages.files([temp]).add(to: draft, via: input))
    try await waitForImages(draft)
    precondition(draft.error == "连接已断开" && draft.imageImportError.isEmpty)
    precondition(draft.photos.count == existing.count + 3)
    precondition(input.selectedRange() == NSRange(location: 0, length: 1))
    precondition(drop.add(to: draft))
    try await waitForImages(draft)
    draft.draft = ""
    precondition(!draft.imageImportError.isEmpty)
    draft.photos = []
    precondition(draft.imageImportError.isEmpty && draft.error == "连接已断开")
    print("PASS image paste, drag and picker batches, mixed files, missing files and draft selection")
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
    // Use the sheet's real shortcuts, independent of the parent window size.
    func previewKey(_ text: String, _ code: UInt16) {
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
        context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
      if !sheet.performKeyEquivalent(with: event) { sheet.sendEvent(event) }
    }
    previewKey("=", 24)
    try await Task.sleep(for: .milliseconds(200))
    let zoomed = panel.bitmapImageRepForCachingDisplay(in: panel.bounds)!
    panel.cacheDisplay(in: panel.bounds, to: zoomed)
    try zoomed.representation(using: .png, properties: [:])!.write(
      to: root.appendingPathComponent("zoom.png"))
    precondition(zoomed.representation(using: .png, properties: [:]) != rep.representation(using: .png, properties: [:]))
    previewKey("r", 15)
    try await Task.sleep(for: .milliseconds(200))
    let rotated = panel.bitmapImageRepForCachingDisplay(in: panel.bounds)!
    panel.cacheDisplay(in: panel.bounds, to: rotated)
    // The fixture is a solid blue 128 × 80 rectangle. Check the actual
    // orientation rather than a fixed point in a screen-dependent sheet.
    func blueAspect(_ bitmap: NSBitmapImageRep) -> Int {
      let x = bitmap.pixelsWide / 2, y = bitmap.pixelsHigh / 2
      func blue(_ x: Int, _ y: Int) -> Bool {
        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
        return color.blueComponent - color.redComponent > 0.45
      }
      let width = stride(from: 0, to: bitmap.pixelsWide, by: 8).filter { blue($0, y) }.count
      let height = stride(from: 0, to: bitmap.pixelsHigh, by: 8).filter { blue(x, $0) }.count
      return width - height
    }
    precondition(blueAspect(rep) > 0 && blueAspect(rotated) < 0)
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
    func editor(_ v: NSView) -> MessageView? {
      if let e = v as? MessageView { return e }
      for child in v.subviews { if let e = editor(child) { return e } }
      return nil
    }
    // Projection only stores the exact nearest committed question ID.
    let ownerRows = [
      Line(id: "t/é", kind: .user, text: "旧问题"),
      Line(id: "t/s", kind: .tool, text: "旧工具"),
      Line(id: "t/e\u{301}", kind: .user, text: "新问题"),
      Line(id: "t/x", kind: .tool, text: "工具"),
      Line(id: "t/y", kind: .tool, text: "同组"),
      Line(id: "t/r", kind: .agent, text: "回答"),
    ]
    let owned = RunGroup.group(ownerRows, pending: Outgoing(index: 2, row: Line(kind: .user, text: "待发送")))
    precondition(owned.count == 6 && owned[3].rows.count == 2 && owned[5].questionID == nil)
    for i in 0..<5 {
      precondition(owned[i].questionID?.utf8.elementsEqual(ownerRows[i < 2 ? 0 : 2].id.utf8) == true)
    }
    // Compare history keys with the original character-delimited split.
    for key in ["", "t", "/x", "a/", "t/x/y", "t/\u{301}", "t/\u{301}/x", "\u{600}/x", "🍀/x"] {
      let expected = key.firstIndex(of: "/").map { key[..<$0] }
      precondition(Line(id: key, kind: .tool, text: "").activityTurn == expected)
    }
    let marker = #"::browser-complete{title="Checked the live transcript"}"#
    precondition(Line(kind: .user, text: marker).browserCompletionTitle == nil)
    precondition(Line(kind: .tool, text: marker).browserCompletionTitle == nil)
    precondition(Line(kind: .agent, text: marker + " more").browserCompletionTitle == nil)
    precondition(Line(kind: .agent, text: "Example " + marker).browserCompletionTitle == nil)
    var completion = Line.BrowserCompletion()
    for text in [marker, marker + " extra", "::browser-complete{title=\"中🙂\"}\r\n", marker] {
      let line = Line(kind: .agent, text: text)
      precondition(completion.title(of: line) == line.browserCompletionTitle)
    }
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
    precondition(SessionActivity.current(c)?.icon == "terminal")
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
    precondition(SessionActivity.current(c) == nil)
    try snap("finished")
    precondition(index.notices.first?.chatID == c.id)
    let background = Chat(.codex, nil, root.path)
    background.title = "后台测试"
    background.running = true
    background.activeTurn = "other"
    m.tabs.append(background)
    index.observe(m.tabs)
    background.event("turn/completed", ["threadId": "", "turn": ["id": "other", "status": "completed"]], nil)
    precondition(index.notices.map(\.chatID) == [c.id, background.id] && m.chat === c)
    let notice = index.notices[1]
    precondition(CompletionAlerts.request(notice, foreground: true) == nil)
    let alert = CompletionAlerts.request(notice, foreground: false)!
    precondition(alert.content.userInfo["chat"] as? String == background.id.uuidString)
    precondition(!alert.content.body.contains(background.title) && alert.trigger == nil)
    let stopped = RecentStore.Notice(chatID: c.id, title: c.title, result: TurnResult(status: "interrupted"))
    precondition(CompletionAlerts.request(stopped, foreground: false) == nil)
    index.notices.removeFirst()
    try await Task.sleep(for: .milliseconds(150))
    try snap("background")
    background.opened = true
    background.ready = true
    index.openNotice(background.id)
    precondition(m.chat === background && index.notices.isEmpty)
    index.openNotice(c.id)
    precondition(m.chat === c)
    print("PASS macOS alert content, suppression, session routing")
    m.tabs.removeLast()
    print("PASS active and background completion notices")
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
    let shared = URL(fileURLWithPath: "/tmp/tandem-" + UUID().uuidString + ".png")
    try png.write(to: shared, options: .withoutOverwriting)
    defer { try? fs.removeItem(at: shared) }
    let sharedSource = ViewedImageSource(itemID: "t/shared", path: shared.path)
    let sharedPreview = try await sharedSource.load(project: root.path)
    precondition(sharedPreview.size.width == 128)
    let output = root.appendingPathComponent("fixture/generated_images/demo")
    try fs.createDirectory(at: output, withIntermediateDirectories: true)
    let file = output.appendingPathComponent("exec-test.png")
    let data = try ProcessInfo.processInfo.environment["TEST_PREVIEW"].map {
      try Data(contentsOf: URL(fileURLWithPath: $0))
    } ?? png
    try data.write(to: file)
    let event: JSON = ["id": "exec-test", "type": "imageGeneration", "status": "completed",
      "savedPath": file.path]
    let generated = Chat.line(event, turn: "gen")!
    let incomplete: JSON = ["id": "exec-test", "type": "imageGeneration", "status": "completed"]
    func embedded(_ bytes: Data) -> JSON {
      var item = incomplete
      item["result"] = bytes.base64EncodedString()
      return item
    }
    func snapshot(_ item: JSON, status: String = "completed") -> HistoryPage {
      let answer: JSON = ["type": "agentMessage", "id": "reply", "text": "这是生成的预览图。"]
      return HistoryPage([["id": "gen", "status": status, "items": [item, answer]]])
    }
    let fallback = Chat.line(embedded(png), turn: "gen")!
    precondition(fallback.photos.first?.data == png)
    precondition(ViewedImageSource.generated(generated, thread: "other") == nil)
    let image = ViewedImageSource.generated(generated, thread: "demo")!
    precondition(ViewedImageSource.generated(fallback, thread: "demo") == image)
    c.lines = []
    c.accept(snapshot(event))
    try await checkUpdate("generated/gen/exec-test")
    try await Task.sleep(for: .milliseconds(500))
    try snap("generated")
    precondition(ThumbnailStore.lookup(image.key(output.path)) != nil)
    let smallBitmap = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: 48, pixelsHigh: 32, bitsPerSample: 8,
      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
      bytesPerRow: 0, bitsPerPixel: 0)!
    let replacement = smallBitmap.representation(using: .png, properties: [:])!
    for (bytes, width) in [(png, 128), (replacement, 48)] {
      c.accept(snapshot(embedded(bytes)))
      let line = c.lines[0]
      precondition(ViewedImageSource.generated(line, thread: "demo") == image)
      precondition(line.photos.first?.data == bytes)
      let key = image.key(output.path, embeddedID: line.photos.first!.id)
      c.accept(snapshot(embedded(bytes)))
      c.accept(snapshot(incomplete))
      precondition(c.lines[0].photos.first?.id == line.photos.first?.id)
      try await checkUpdate("generated/gen/exec-test")
      for _ in 0..<100 {
        if ThumbnailStore.lookup(key) != nil { break }
        try await Task.sleep(for: .milliseconds(20))
      }
      precondition(ThumbnailStore.lookup(key)?.size.width == CGFloat(width))
    }
    let alternateFile = output.appendingPathComponent("new.png")
    try png.write(to: alternateFile)
    var alternate = event
    alternate["savedPath"] = alternateFile.path
    let imageChat = Chat(.codex, Session(id: "demo", title: "image", cwd: root.path), root.path)
    imageChat.running = true
    imageChat.accept(snapshot(embedded(replacement), status: "inProgress"))
    imageChat.event("item/completed", ["threadId": "demo", "turnId": "gen", "item": alternate], nil)
    precondition(imageChat.lines[0].photos.isEmpty && imageChat.lines[0].activity?.paths == [alternateFile.path])
    imageChat.running = false
    for raw in [alternate, event] {
      c.accept(snapshot(embedded(replacement)))
      c.accept(snapshot(raw))
      c.accept(snapshot(incomplete))
      let source = ViewedImageSource.generated(c.lines[0], thread: "demo")!
      precondition(c.lines[0].photos.isEmpty && source.path == raw.str("savedPath"))
      precondition(source.key(output.path) == image.key(output.path) || source.path == alternateFile.path)
    }
    try await checkUpdate("generated/gen/exec-test")
    try await Task.sleep(for: .milliseconds(100))
    print("PASS same tool and path, file to embedded, corrected payload, file again")
    let outputRow = feed.documentView!.subviews.max { $0.frame.minY < $1.frame.minY }!
    click(outputRow, x: 120, y: 72)
    try await Task.sleep(for: .milliseconds(500))
    precondition(w.attachedSheet != nil)
    print("PASS shared temporary image, generated output after reply, embedded fallback and preview")
    let race = Chat(.codex, Session(id: "test", title: "test", cwd: root.path), root.path)
    race.running = true
    race.ready = true
    race.activeTurn = "old"
    race.draft = "保留补充"
    race.supplement()
    race.activeTurn = "new"
    race.draft = "保留新输入"
    try await Task.sleep(for: .milliseconds(70))
    precondition(race.draft == "保留补充\n保留新输入" && race.running && !race.supplementNotice.isEmpty)
    print("PASS stale steering preserves drafts")
    w.orderOut(nil)
  }
}
