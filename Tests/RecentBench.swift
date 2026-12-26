import SwiftUI

@main struct Bench {
  @MainActor static func main() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
      do { try await run(); exit(0) } catch { print("FAIL", error); exit(1) }
    }
    app.run()
  }
  @MainActor static func run() async throws {
    let dir = URL(fileURLWithPath: CommandLine.arguments[1])
    let suite = ProcessInfo.processInfo.environment["TANDEM_CI_SUITE"]
    let functional = suite == "functional"
    let performance = suite == "performance"
    let model = Model()
    model.storage = dir.appendingPathComponent("test.plist")
    UserDefaults.standard.set(1, forKey: "Tandem.recents.visibility")
    let rows = (0..<50).map {
      Session(
        id: "sample-\($0)",
        title: ["优化聊天页面与附件", "整理本周开发笔记", "修复长对话中的滚动偏移", "更新首页交互", "研究原生应用"][min($0, 4)]
          + ($0 > 4 ? " · \($0)" : ""), cwd: dir.path,
        updated: Date(timeIntervalSince1970: Double(1000 - $0)))
    }
    model.snapshots[.codex] = Snapshot(info: "fixture", canList: true, sessions: rows)
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: 400, pixelsHigh: 280, bitsPerSample: 8, samplesPerPixel: 4,
      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.systemTeal.setFill()
    NSRect(x: 0, y: 0, width: 400, height: 280).fill()
    NSGraphicsContext.restoreGraphicsState()
    let image = Attachment(data: rep.representation(using: .png, properties: [:])!)
    let chats = rows.prefix(5).map { row in
      let c = Chat(.codex, row, dir.path)
      c.opened = true
      c.ready = true
      c.draft = "中文草稿 " + row.id
      c.photos = [image]
      c.selected = "fixture"
      c.manualEffort = true
      c.effort = "high"
      for i in 0..<65 {
        c.lines.append(
          Line(id: "\(row.id)/u\(i)", kind: .user, text: "检查渲染效果 \(i)", photos: [image]))
        c.lines.append(
          Line(
            id: "\(row.id)/r\(i)", kind: .agent,
            text:
              "### \(row.title)\n\n第 \(i) 次长对话测试。\n\n| 指标 | 结果 |\n| --- | --- |\n| 渲染 | 正常 |\n\n```swift\nlet value = \(i)\n```"
          ))
      }
      model.register(c)
      return c
    }
    func now() -> Double { CACurrentMediaTime() * 1000 }
    model.focus(chats[0])
    let start = now()
    let w = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1150, height: 720),
      styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    w.titlebarAppearsTransparent = true
    w.titleVisibility = .hidden
    let index = RecentStore()
    let host = NSHostingView(rootView: Desk(model: model, index: index))
    w.contentView = host
    w.alphaValue = 0
    w.makeKeyAndOrderFront(nil)
    NSApp.activate()
    func feed(_ v: NSView) -> FeedScroll? {
      if v.isHidden { return nil }
      if let f = v as? FeedScroll { return f }
      for child in v.subviews { if let f = feed(child) { return f } }
      return nil
    }
    func draw() {
      host.layoutSubtreeIfNeeded()
      host.displayIfNeeded()
    }
    draw()
    print("cold window", now() - start)
    try await Task.sleep(for: .milliseconds(650))
    func snap(_ name: String) throws {
      draw()
      let r = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
      host.cacheDisplay(in: host.bounds, to: r)
      try r.representation(using: .png, properties: [:])!.write(
        to: dir.appendingPathComponent(name + ".png"))
    }
    try snap("recent")
    var times = [Double]()
    var misses = 0
    var crossed = 0
    var overlaps = 0
    let begin = now()
    let cpu = clock()
    // Both paths finish on chats[0] before the eviction and anchor checks.
    for k in 0..<(functional ? 6 : 102) {
      let c = chats[(k + 1) % 3]
      let t = now()
      model.focus(c)
      draw()
      if k >= 2 { times.append(now() - t) }
      if let f = feed(host) {
        if f.chat !== c || f.visibleIDs.contains(where: { !$0.contains(c.sessionID) }) {
          crossed += 1
        }
        if f.visibleIDs.isEmpty { misses += 1 }
        let cells = f.documentView!.subviews.filter { $0.frame.intersects(f.contentView.bounds) }
          .sorted { $0.frame.minY < $1.frame.minY }
        if zip(cells, cells.dropFirst()).contains(where: { $0.frame.maxY > $1.frame.minY }) {
          overlaps += 1
        }
      } else {
        misses += 1
      }
      try await Task.sleep(for: .milliseconds(14))
    }
    if !functional {
      var mem = rusage()
      getrusage(RUSAGE_SELF, &mem)
      print(
        "hot", times.sorted()[49], times.sorted()[94], times.sorted()[98], "ms; wall ms",
        now() - begin, "cpu ms", Double(clock() - cpu) / 1000, "peak MiB", mem.ru_maxrss / 1_048_576,
        "blank", misses, "wrong", crossed, "overlap", overlaps)
    }
    let f = feed(host)!
    f.contentView.scroll(to: NSPoint(x: 0, y: f.maximum - 940))
    f.reflectScrolledClipView(f.contentView)
    draw()
    let mark = f.reading
    for c in chats.dropFirst() {
      model.focus(c)
      draw()
      try await Task.sleep(for: .milliseconds(95))
    }
    let t = now()
    model.focus(chats[0])
    draw()
    print("evicted", now() - t, mark as Any, feed(host)?.reading as Any)
    try await Task.sleep(for: .milliseconds(220))
    let recovered = feed(host)?.reading
    print("anchor", recovered?.id == mark?.id, abs((mark?.offset ?? 0) - (recovered?.offset ?? 0)))
    precondition(
      chats.allSatisfy {
        $0.draft == "中文草稿 " + $0.sessionID && $0.photos.count == 1 && $0.effort == "high"
      })
    let file = dir.appendingPathComponent("mock.plist")
    try PropertyListEncoder().encode(RecentCache(rows: rows.map { RecentEntry($0) }, pins: []))
      .write(to: file)
    index.rows = []
    draw()
    let before = now()
    index.restore(file)
    let decode = now() - before
    draw()
    print("index decode", decode, index.rows.count, "cached sidebar", now() - before)
    precondition(index.rows.count == 50 && recovered?.id == mark?.id)
    func click(_ x: CGFloat, _ y: CGFloat, _ count: Int = 1) async throws {
      let pt = NSPoint(x: x, y: host.bounds.height - y)
      for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        w.sendEvent(
          NSEvent.mouseEvent(
            with: type, location: pt, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
            context: nil, eventNumber: 0, clickCount: count, pressure: 1)!)
      }
      try await Task.sleep(for: .milliseconds(22))
      draw()
    }
    @MainActor func checkClicks(_ count: Int) async throws {
      for i in 0..<count {
        let k = (i + 1) % 3
        try await click(85, 174 + CGFloat(k * 33))
        if model.chat !== chats[k] || feed(host)?.chat !== chats[k]
          || feed(host)?.visibleIDs.isEmpty != false
        {
          print("click failed", i, model.chat?.sessionID ?? "nil")
          try snap("fail")
          exit(7)
        }
      }
      print("PASS", count, "clicks")
    }
    if performance {
      // Let the restored sidebar settle without running the input/UI fixtures.
      try await Task.sleep(for: .milliseconds(100))
      draw()
      try await checkClicks(100)
      w.orderOut(nil)
      if misses + crossed + overlaps > 0 { exit(3) }
      return
    }
    func input(_ v: NSView) -> MessageView? {
      if v.isHidden { return nil }
      if let e = v as? MessageView { return e }
      for child in v.subviews { if let e = input(child) { return e } }
      return nil
    }
    guard let e = input(host), e.chat === chats[0] else { exit(5) }
    w.makeFirstResponder(e)
    e.setMarkedText(
      "中文输入", selectedRange: NSRange(location: 4, length: 0),
      replacementRange: NSRange(location: e.string.utf16.count, length: 0))
    for i in 0..<20 {
      chats[2].lines.append(Line(id: "sample-2/update-\(i)", kind: .agent, text: "后台输出"))
      try await Task.sleep(for: .milliseconds(8))
    }
    draw()
    print(
      "marked", e.hasMarkedText(), e.string.hasSuffix("中文输入"), "anchor",
      feed(host)?.reading?.id == mark?.id)
    guard e.hasMarkedText(), e.string.hasSuffix("中文输入"), feed(host)?.reading?.id == mark?.id else {
      exit(6)
    }
    e.unmarkText()
    e.didChangeText()
    // The hosted Mac may shrink the requested 1150 pt window to the screen.
    // The notification is centered over the transcript, not the whole window.
    guard let visible = feed(host) else { exit(5) }
    let center = visible.convert(visible.bounds, to: host).midX
    print("window", host.bounds.size, "center", center, "key", w.isKeyWindow)
    for i in 0...1 {
      index.notices = [.init(chatID: chats[i].id, title: "示例会话", result: .init(status: "completed"))]
      try await Task.sleep(for: .milliseconds(100))
      try snap("notice-\(i)")
      try await click(center + (i == 0 ? 36 : 63), 69)
      guard index.notices.isEmpty, model.chat === chats[0] else { print("dismiss failed", i); exit(12) }
    }
    print("PASS notice dismissal")
    let expandedWidth = feed(host)!.bounds.width
    for collapsed in [true, false] {
      try await click(collapsed ? 248 : 108, collapsed ? 68 : 26)
      try await Task.sleep(for: .milliseconds(250))
      draw()
      guard let active = feed(host), active.chat === chats[0],
        !active.visibleIDs.isEmpty, (active.bounds.width > expandedWidth) == collapsed
      else { print("sidebar toggle failed", collapsed); exit(11) }
      try snap(collapsed ? "collapsed" : "expanded")
    }
    print("PASS sidebar header collapse and glass expansion")
    // Both counts leave chats[1] active for the following UI checks.
    try await checkClicks(functional ? 4 : 100)
    for x in [231, 267] {
      try await click(CGFloat(x), 16)
      precondition(model.chat === chats[1])
    }
    for (inset, name) in [(128, "activity"), (54, "files"), (54, "closed")] {
      try await click(host.bounds.width - CGFloat(inset), 26)
      try await Task.sleep(for: .milliseconds(450))
      try snap(name)
      precondition(model.chat === chats[1])
    }
    try await click(340, 18)
    precondition(model.chat === chats[1] && feed(host)?.chat === chats[1])
    try snap("title-stays")
    print("PASS title preserves selection")
    for (key, code, target) in [("[", 33, chats[0]), ("]", 30, chats[1])] {
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
        context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false,
        keyCode: UInt16(code))!
      let handled = w.performKeyEquivalent(with: event)
      try await Task.sleep(for: .milliseconds(100))
      draw()
      guard model.chat === target && feed(host)?.chat === target else {
        print("shortcut failed", key, handled, model.chat?.sessionID ?? "nil")
        exit(18)
      }
    }
    print("PASS keyboard navigation")
    guard let activeFeed = feed(host), activeFeed.chat === chats[1] else { exit(20) }
    activeFeed.contentView.scroll(to: NSPoint(x: 0, y: activeFeed.maximum - 950))
    activeFeed.reflectScrolledClipView(activeFeed.contentView)
    draw()
    try await Task.sleep(for: .milliseconds(100))
    let draft = chats[1].draft
    guard activeFeed.reading != nil else { exit(20) }
    let arrow = "\u{F701}"
    let latest = NSEvent.keyEvent(with: .keyDown, location: .zero,
      modifierFlags: [.option, .command, .function, .numericPad],
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
      context: nil, characters: arrow, charactersIgnoringModifiers: arrow, isARepeat: false,
      keyCode: 125)!
    let jumped = w.performKeyEquivalent(with: latest)
    try await Task.sleep(for: .milliseconds(100))
    draw()
    guard jumped, activeFeed.reading == nil, abs(activeFeed.y - activeFeed.maximum) < 1,
      model.chat === chats[1], chats[1].draft == draft, chats[0].draft.hasSuffix("中文输入")
    else { print("return shortcut failed", jumped, activeFeed.maximum - activeFeed.y); exit(20) }
    print("PASS return shortcut targets visible conversation, keeps drafts")
    try await click(218, 68)
    try snap("search")
    guard let field = w.firstResponder as? NSTextView, field.isFieldEditor else {
      print("missing search editor", w.isKeyWindow)
      exit(14)
    }
    let missing = "不存在的会话"
    field.insertText(missing, replacementRange: NSRange(location: 0, length: 0))
    try await Task.sleep(for: .milliseconds(90))
    guard index.query == missing else { exit(15) }
    w.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
      context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!)
    try await Task.sleep(for: .milliseconds(90))
    guard index.query == missing, model.chat === chats[1],
      let active = w.firstResponder as? NSTextView, active.isFieldEditor
    else { print("empty search submitted or lost focus"); exit(19) }
    active.insertText("开发笔记", replacementRange: NSRange(location: 0, length: active.string.utf16.count))
    try await Task.sleep(for: .milliseconds(90))
    guard index.query == "开发笔记" else { exit(15) }
    try snap("filtered")
    try await click(218, 68)
    guard index.query.isEmpty, (w.firstResponder as? MessageView)?.chat === chats[1] else {
      print("composer not restored", index.query, w.isKeyWindow, w.firstResponder as Any)
      try snap("focus-failed")
      exit(16)
    }
    print("PASS empty search retains focus, closing search restores the composer")
    for width in [980, 1300, 760, 895, 1150] {
      w.setContentSize(NSSize(width: width, height: 720))
      try await Task.sleep(for: .milliseconds(90))
      draw()
      if width == 760 { try snap("compact") }
      guard feed(host)?.chat === chats[1], feed(host)?.visibleIDs.isEmpty == false else { exit(8) }
    }
    try await click(70, 106)
    for _ in 0..<100 where model.chat?.ready != true { try await Task.sleep(for: .milliseconds(40)) }
    try snap("new-home")
    guard let blank = model.chat, blank.sessionID.isEmpty, blank.cwd == NSHomeDirectory(),
      blank.ready, blank.error.isEmpty, blank.lines.isEmpty, w.attachedSheet == nil else {
      print("new conversation failed", model.chat?.error ?? "no chat")
      exit(17)
    }
    model.focus(chats[1])
    model.dismiss(blank)
    try await Task.sleep(for: .milliseconds(120))
    try await click(90, 207)
    try await click(90, 207, 2)
    try await Task.sleep(for: .milliseconds(330))
    print("double click rename", w.attachedSheet != nil)
    if w.attachedSheet == nil { exit(10) }
    w.orderOut(nil)
    if misses + crossed + overlaps > 0 { exit(3) }
  }
}
