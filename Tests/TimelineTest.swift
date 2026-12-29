import SwiftUI

// Exercise the foreground editor in an invisible fixture without activating
// the test app or taking keyboard focus from the developer's window.
private final class TimelineWindow: NSWindow {
  override var isKeyWindow: Bool { true }
}

@main struct TimelineTest {
  #if !BASELINE
    @MainActor static func checkMessageHover() {
      let hover = MessageHover()
      let user = hover.tracking(.user("turn/q"), owner: UUID())
      let first = hover.tracking(.turn("turn"), owner: UUID())
      let last = hover.tracking(.turn("turn"), owner: UUID())
      precondition(hover.active == nil)
      user.wrappedValue = true
      precondition(hover.active == .user("turn/q"))
      first.wrappedValue = true
      user.wrappedValue = false
      precondition(hover.active == .turn("turn") && !user.wrappedValue)
      last.wrappedValue = true
      first.wrappedValue = false
      precondition(hover.active == .turn("turn") && last.wrappedValue)
      last.wrappedValue = false
      precondition(hover.active == nil)
      user.wrappedValue = true
      hover.clear()
      precondition(hover.active == nil && !user.wrappedValue)
      let composed = hover.tracking(.turn("é"), owner: UUID())
      let decomposed = hover.tracking(.turn("e\u{301}"), owner: UUID())
      composed.wrappedValue = true
      precondition(hover.active == .turn("é") && hover.active != .turn("e\u{301}"))
      decomposed.wrappedValue = true
      composed.wrappedValue = false
      precondition(hover.active == .turn("e\u{301}") && hover.active != .turn("é"))
      precondition(MessageHover.Target.user("é") != .user("e\u{301}"))
      precondition(MessageHover.Target.unscoped("é") != .unscoped("e\u{301}"))
      precondition(MessageHover.Target.unscoped(nil) == .unscoped(nil))
      print("PASS exclusive hover, late exits across reply slices and clearing on focus loss")

      // The landing row keeps its hosting view when a local prompt gets a
      // server ID. Exercise the same SwiftUI state without a tracking window.
      func prompt(_ id: String) -> some View {
        MessageActions(hover: hover, target: .user(id), alignment: .bottomTrailing) { EmptyView() }
          .frame(width: 140, height: 60)
      }
      func region(_ view: NSView) -> HoverRegion.Region? {
        if let match = view as? HoverRegion.Region { return match }
        for child in view.subviews { if let match = region(child) { return match } }
        return nil
      }
      let host = NSHostingView(rootView: prompt("local"))
      host.frame = NSRect(x: 0, y: 0, width: 140, height: 60)
      host.layoutSubtreeIfNeeded()
      guard let local = region(host) else { preconditionFailure("missing local prompt") }
      local.change?(true)
      precondition(hover.active == .user("local"))
      host.rootView = prompt("turn/posted")
      host.layoutSubtreeIfNeeded()
      guard let posted = region(host) else { preconditionFailure("missing posted prompt") }
      posted.change?(true)
      local.change?(false)
      precondition(hover.active == .user("turn/posted"))
      print("PASS hover retargets a reused prompt and ignores its earlier exit")
    }

    @MainActor static func checkMessageCopy() {
      let chat = Chat(.codex, Session(id: "copy", title: "复制", cwd: "/tmp"), "/tmp")
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally(); chat.close() }
      let pending = Line(kind: .user, text: "待发的问题")
      precondition(MessageTools(row: pending, questionID: nil, chat: chat).copy(to: board))
      precondition(board.string(forType: .string) == pending.text)

      let code = String(repeating: "let 数据_A = 1 // 👨‍💻\r\n", count: 5000)
      var answer = Line(id: "t/é", kind: .agent, text: "说明\n\n```swift\r\n" + code + "```\r\n结尾一")
      chat.lines = [pending, answer]
      var scanner = ReplySlices()
      let pieces = scanner.render(answer.text)
      precondition(pieces.count == 3)
      // Open a menu on each piece, then let the stream advance.
      let menus = pieces.indices.map { i in
        var row = answer
        if i < pieces.count - 1 { row.text = pieces[i] }
        return MessageTools(row: row, questionID: pending.id, chat: chat)
      }
      answer.text += "🙂\r\n最后一行"
      chat.lines = [pending, answer, Line(id: answer.id, kind: .user, text: "隐藏的重复 ID")]
      for menu in menus {
        precondition(menu.copy(to: board))
        precondition(board.string(forType: .string)?.utf8.elementsEqual(answer.text.utf8) == true)
      }
      for lines in [[], [Line(id: answer.id, kind: .tool, text: "工具输出")],
        [Line(id: "t/e\u{301}", kind: .agent, text: "不同原始 ID")]]
      {
        chat.lines = lines
        for menu in menus { precondition(!menu.copy(to: board)) }
        precondition(board.string(forType: .string)?.utf8.elementsEqual(answer.text.utf8) == true)
      }
      let first = Line(id: "t/first", kind: .agent, text: "**准备**")
      chat.lines = [
        Line(id: "older/end", kind: .agent, text: "上一轮"),
        Line(id: "t/user", kind: .user, text: "问题"), first,
        Line(id: "t/tool", kind: .tool, text: "命令输出"),
        Line(id: "t/ui", kind: .agent, text: #"::browser-complete{title="操作结束"}"#),
        Line(id: "t/steer", kind: .user, text: "补充说明"), answer,
        Line(id: "new/next", kind: .agent, text: "下一轮")
      ]
      precondition(MessageClipboard.copyReply(endingAt: answer.id, in: chat, to: board))
      let expected = first.text + "\n\n" + answer.text
      precondition(board.string(forType: .string)?.utf8.elementsEqual(expected.utf8) == true)
      chat.lines = [Line(kind: .agent, text: "上一轮"), pending,
        Line(kind: .agent, text: "第一段"), Line(kind: .tool, text: "日志"),
        Line(id: "end", kind: .agent, text: "第二段")]
      precondition(MessageClipboard.copyReply(endingAt: "end", in: chat, to: board))
      precondition(!MessageClipboard.copyReply(endingAt: answer.id, in: chat, to: board))
      precondition(board.string(forType: .string) == "第一段\n\n第二段")
      print("PASS whole reply copy excludes tools, UI markers, prompts and neighboring turns")
      print("PASS whole-message copy across frozen and live slices, pending question and stale menus")
    }
  #endif

  @MainActor static func main() async throws {
    _ = NSApplication.shared
    let functional = ProcessInfo.processInfo.environment["TANDEM_CI_SUITE"] == "functional"
    let rounds = functional ? 16 : 80
    let dir = URL(fileURLWithPath: CommandLine.arguments[1])
    let m = Model()
    m.storage = dir.appendingPathComponent("test.plist")
    func sample(_ name: String) -> Chat {
      let c = Chat(.agy, Session(id: name, title: name, cwd: "/tmp"), "/tmp")
      c.ready = true
      c.opened = true
      for i in 0..<rounds {
        c.lines.append(Line(kind: .user, text: "\(name) · 测试对话  \(i)"))
        c.lines.append(Line(kind: .tool, text: "abc", label: "工具"))
        c.lines.append(
          Line(
            kind: .agent,
            text: """
              ### \(name) · 第 \(i) 轮
              这一段用于验证切换时的 **首屏** 和滚动流畅度，支持 `Swift` 和 [链接](https://example.com)。

              | 项目 | 状态 | 速度 |
              | --- | --- | ---: |
              | 渲染 | 正常 | 120 |
              | 滚动 | 正常 | 90 |

              ```swift
              let value = \(i)
              print(item.value)
              ```

              已完成第 \(i) 轮检查。
              """))
      }
      m.register(c)
      return c
    }
    let a = sample("ALPHA")
    let b = sample("BETA")
    let cold = Chat(.codex, Session(id: "fake", title: "新打开的会话", cwd: "/tmp"), "/tmp")
    cold.opened = true
    m.register(cold)
    m.focus(cold)
    let host = NSHostingView(
      rootView: Desk(model: m).frame(width: 1110, height: 720).background(Color.white).environment(
        \.colorScheme, .light))
    let w = TimelineWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1110, height: 720), styleMask: .borderless,
      backing: .buffered, defer: false)
    w.contentView = host
    w.alphaValue = 0
    w.orderFront(nil)
    @discardableResult func capture(_ name: String, view: NSView? = nil) throws -> Data {
      let target = view ?? host
      target.layoutSubtreeIfNeeded()
      let rep = target.bitmapImageRepForCachingDisplay(in: target.bounds)!
      target.cacheDisplay(in: target.bounds, to: rep)
      let data = rep.representation(using: .png, properties: [:])!
      try data.write(to: dir.appendingPathComponent(name + ".png"))
      return data
    }
    try await Task.sleep(for: .milliseconds(400))
    if !functional { try capture("cold") }
    var samples = [Double]()
    for k in 0..<(functional ? 4 : 12) {
      let start = functional ? nil : DispatchTime.now().uptimeNanoseconds
      m.focus(k % 2 == 0 ? a : b)
      host.layoutSubtreeIfNeeded()
      host.displayIfNeeded()
      if let start { samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6) }
      try await Task.sleep(for: .milliseconds(100))
      if !functional && k == 1 { try capture("second") }
    }
    if !functional {
      let warm = samples.dropFirst(2).sorted()
      print("Switch ms", samples, "median", (warm[4] + warm[5]) / 2)
      try capture("last")
    }
    #if !BASELINE
      checkMessageCopy()
      checkMessageHover()
      @MainActor func active(_ view: NSView) -> FeedScroll? {
        if view.isHidden { return nil }
        if let feed = view as? FeedScroll { return feed }
        for child in view.subviews { if let feed = active(child) { return feed } }
        return nil
      }
      func getFeed(_ c: Chat) -> FeedScroll {
        host.layoutSubtreeIfNeeded()
        let feed = active(host)!
        precondition(feed.chat === c)
        if !c.lines.isEmpty { precondition(!feed.visibleIDs.isEmpty) }
        return feed
      }
      let feed = getFeed(b)
      func click(_ point: NSPoint) {
        for e in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
          w.sendEvent(
            NSEvent.mouseEvent(
              with: e, location: point, modifierFlags: [],
              timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
              context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
        }
      }
      // The copy affordance tracks enter/exit in AppKit without capturing
      // text or forcing every SwiftUI host to observe the scrolling clip.
      @MainActor func messageRegion(_ view: NSView) -> HoverRegion.Region? {
        if let region = view as? HoverRegion.Region,
          region.trackingAreas.contains(where: { $0.options.contains(.activeInKeyWindow) }) {
          let r = region.convert(region.bounds, to: host)
          if r.width > 300 && r.minY > 65 && r.maxY < host.bounds.height - feed.footer {
            return region
          }
        }
        for child in view.subviews {
          if let result = messageRegion(child) { return result }
        }
        return nil
      }
      // Allow the prefetched rows above the viewport to finish measuring
      // before comparing absolute scroll offsets across pointer events.
      try await Task.sleep(for: .milliseconds(500))
      guard let region = messageRegion(feed) else { exit(22) }
      let position = region.convert(region.bounds, to: host)
      precondition(region.hitTest(NSPoint(x: region.frame.midX, y: region.frame.midY)) == nil)
      let area = region.trackingAreas.filter { $0.options.contains(.inVisibleRect) }
      precondition(area.count == 1 && region.bounds.insetBy(dx: -1, dy: -1).contains(region.visibleRect))
      let before = feed.y
      var hovered: Data?
      for entering in [true, false] {
        let event = NSEvent.enterExitEvent(with: entering ? .mouseEntered : .mouseExited,
          location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: w.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!
        if entering { region.mouseEntered(with: event) } else { region.mouseExited(with: event) }
        try await Task.sleep(for: .milliseconds(240))
        let image = try capture(entering ? "hover" : "exit")
        if entering { hovered = image } else { precondition(hovered != image) }
        precondition(feed.y == before && region.convert(region.bounds, to: host) == position,
          "hover switched offset \(before) to \(feed.y), frame \(position) to \(region.convert(region.bounds, to: host))")
      }
      print("PASS copy hover preserves layout and passes through text hits", position)
      // Select a real identifier in the last visible code block. Quoting must
      // append to this tab's draft without sending or leaking to another tab.
      @MainActor func lastCode(_ view: NSView) -> SelectionView? {
        if let view = view as? SelectionView, view.isCode, view.string.contains("let value = \(rounds - 1)") {
          return view
        }
        for child in view.subviews { if let match = lastCode(child) { return match } }
        return nil
      }
      guard let codeView = lastCode(feed), let wrapper = feed.superview as? FeedContainer else {
        exit(20)
      }
      let expected = (codeView.string as NSString).range(of: "value", options: .backwards)
      let word = codeView.selectionRange(
        forProposedRange: NSRange(location: expected.location + 2, length: 0),
        granularity: .selectByWord)
      precondition(word == expected)
      b.draft = "保留草稿"
      try await Task.sleep(for: .milliseconds(100))
      w.makeFirstResponder(codeView)
      codeView.setSelectedRange(word)
      try await Task.sleep(for: .milliseconds(120))
      guard let button = wrapper.accessory.bubble else { exit(21) }
      click(button.convert(NSPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil))
      try await Task.sleep(for: .milliseconds(200))
      precondition(b.draft == "保留草稿\n\n> value\n\n" && !b.running && a.draft.isEmpty)
      precondition(
        (w.firstResponder as? MessageView)?.chat === b && wrapper.accessory.bubble == nil)
      print("PASS Comment quotes one identifier into the existing draft and restores focus")
      b.draft = ""
      try await Task.sleep(for: .milliseconds(120))
      func move(_ f: FeedScroll, _ y: CGFloat) {
        f.contentView.scroll(to: NSPoint(x: 0, y: max(0, min(f.maximum, y))))
        f.reflectScrolledClipView(f.contentView)
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        precondition(!f.visibleIDs.isEmpty)
      }
      print("start", feed.y, feed.maximum, feed.visibleIDs.count)
      var frames = [Double]()
      for i in 0..<(functional ? 8 : 60) {
        let start = functional ? nil : DispatchTime.now().uptimeNanoseconds
        move(feed, feed.y - (i % 3 == 2 ? 360 : 110))
        if let start { frames.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6) }
        try await Task.sleep(for: .milliseconds(18))
        if i == 15 { try capture("scroll") }
      }
      if !functional {
        print(
          "60 scroll checks", frames.sorted()[30], frames.sorted()[56], frames.max()!, feed.y,
          feed.maximum)
        try capture("up")
      }
      guard let bookmark = feed.reading else { exit(11) }
      m.focus(a)
      try await Task.sleep(for: .milliseconds(150))
      _ = getFeed(a)
      let stamp = feed.stamp
      for i in 1...(functional ? 3 : 18) {
        b.lines.append(Line(kind: .agent, text: "切换期间后台生成的内容 " + String(i)))
        try await Task.sleep(for: .milliseconds(20))
        precondition(feed.stamp == stamp, "background transcript rendered")
      }
      b.lines.insert(
        contentsOf: [Line(kind: .user, text: "加载的历史"), Line(kind: .agent, text: "此前的历史")], at: 0)
      try await Task.sleep(for: .milliseconds(150))
      m.focus(b)
      try await Task.sleep(for: .milliseconds(200))
      let restored = getFeed(b)
      guard stamp != b.revision && restored.stamp == b.revision else {
        print("stale feed", stamp, restored.stamp, b.revision)
        exit(19)
      }
      print("PASS hidden feed stayed at", stamp, "then caught up to", b.revision)
      print("restore", bookmark, restored.reading as Any)
      guard restored.reading?.id == bookmark.id,
        abs((restored.reading?.offset ?? 10000) - bookmark.offset) < 2
      else { exit(12) }
      if !functional { try capture("restored") }
      let pt = restored.convert(
        NSPoint(x: restored.bounds.midX, y: restored.bounds.maxY - restored.footer - 24), to: nil)
      click(pt)
      try await Task.sleep(for: .milliseconds(480))
      print("jump", restored.y, restored.maximum)
      if !functional { try capture("jump") }
      if restored.reading != nil { exit(13) }
      m.focus(cold)
      try await Task.sleep(for: .milliseconds(80))
      cold.lines = [
        Line(kind: .user, text: "想学习 Swift"), Line(id: "t/live", kind: .agent, text: "\n### 第一个标题\n\n这是文字。\n"),
      ]
      cold.ready = true
      cold.running = true
      try await Task.sleep(for: .milliseconds(200))
      let f = getFeed(cold)
      let pipe = Pipe()
      #if TANDEM_RUST
        let direct = cold.rpc.onDelta!
        var accelerated = 0
        cold.rpc.onDelta = { accelerated += 1; direct($0) }
      #endif
      cold.rpc.startReading(pipe.fileHandleForReading, engine: .codex, useRust: true)
      func send(_ text: String) throws {
        let params = ["threadId": cold.sessionID, "turnId": "t", "itemId": "live", "delta": text]
        var line = try JSONSerialization.data(withJSONObject:
          ["method": "item/agentMessage/delta", "params": params] as JSON)
        line.append(10)
        try pipe.fileHandleForWriting.write(contentsOf: line)
      }
      // Preserve all 50 paragraphs so the tail stays outside the viewport
      // during composition, but send them in fewer events for correctness.
      let batch = functional ? 5 : 1
      for start in stride(from: 0, to: 50, by: batch) {
        let text = (start..<(start + batch)).map { "第 \($0) 行 **流式输出**，检查换行与滚动\n\n" }.joined()
        try send(text)
        try await Task.sleep(for: .milliseconds(20))
        precondition(!f.visibleIDs.isEmpty)
      }
      // Check the live feed before a phase change could mask a missed update.
      for _ in 0..<50 {
        if cold.lines.last?.text.contains("第 49 行") == true,
          f.stamp == cold.revision && f.maximum > 0 && abs(f.y - f.maximum) < 2 { break }
        try await Task.sleep(for: .milliseconds(20))
      }
      guard cold.lines.last?.text.contains("第 49 行") == true,
        f.stamp == cold.revision, f.maximum > 0, abs(f.y - f.maximum) < 2 else {
        print("stalled stream", f.stamp, cold.revision, f.y, f.maximum)
        exit(24)
      }
      precondition(f.incrementalUpdates > 0)
      if !functional { try capture("streaming") }
      print("PASS live stream followed to bottom before completion", f.stamp)
      // Exercise production scheduling and SwiftUI observation without a
      // manual flush or explicit feed update during Chinese text composition.
      move(f, 95)
      try await Task.sleep(for: .milliseconds(200))
      guard let editor = w.firstResponder as? MessageView, editor.chat === cold,
        let reading = f.reading else { exit(25) }
      editor.setMarkedText("周末", selectedRange: NSRange(location: 2, length: 0),
        replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
      let patches = f.incrementalUpdates
      let composing = functional ? 8 : 36
      let expectedText = cold.lines.last!.text + String(repeating: "继续🙂", count: composing)
      for _ in 0..<composing {
        try send("继续🙂")
        try await Task.sleep(for: .milliseconds(8))
        precondition(f.reading?.id == reading.id && abs((f.reading?.offset ?? -100) - reading.offset) < 1)
      }
      for _ in 0..<50 {
        if cold.lines.last?.text == expectedText && f.deferredThrough == cold.revision { break }
        try await Task.sleep(for: .milliseconds(20))
      }
      precondition(cold.lines.last?.text == expectedText && f.deferredThrough == cold.revision)
      precondition(editor.hasMarkedText() && editor.string.hasSuffix("周末"))
      precondition(f.incrementalUpdates == patches)
      if !functional { try capture("reading") }
      move(f, f.maximum)
      precondition(f.stamp == cold.revision && f.incrementalUpdates == patches + 1)
      precondition(editor.hasMarkedText() && abs(f.maximum - f.y) < 2)
      editor.unmarkText()
      editor.didChangeText()
      #if TANDEM_RUST
        precondition(accelerated == 50 / batch + composing)
        print("PASS \(accelerated) Rust deltas through the production reader and AppKit timeline")
      #endif
      print("PASS real event queue, deferred while reading, single catch-up, marked Chinese input")
      cold.finish()
      try await Task.sleep(for: .milliseconds(300))
      print("after stream", f.y, f.maximum)
      if !functional { try capture("stream") }
      guard abs(f.maximum - f.y) < 2 else { exit(14) }
      cold.running = true
      cold.activeTurn = "fixture-turn"
      try pipe.fileHandleForWriting.close()
      try await Task.sleep(for: .milliseconds(200))
      precondition(cold.link == .reconnecting(1) && ReplyState.current(cold) == .unknown)
      if !functional { try capture("reconnecting") }
      cold.close()
      // Exercise an actual tool disclosure, reflow after a width change and LRU eviction.
      m.focus(a)
      try await Task.sleep(for: .milliseconds(180))
      let af = getFeed(a)
      let beforeHeight = af.maximum
      let tool = af.documentView!.subviews.first { view in
        view.frame.midY > af.y + 62 && view.frame.midY < af.y + af.bounds.height - af.footer
          && view.frame.height < 30
          && view.frame.height > 10
      }
      if let tool {
        click(tool.convert(NSPoint(x: 30, y: tool.bounds.midY), to: nil))
        try await Task.sleep(for: .milliseconds(260))
        if !functional { try capture("tool") }
        print("tool expansion", beforeHeight, af.maximum)
        if af.maximum <= beforeHeight { exit(15) }
      } else {
        exit(16)
      }
      move(af, af.maximum - 1750)
      try await Task.sleep(for: .milliseconds(250))
      let oldMark = af.reading!
      let d = sample("DELTA")
      let e = sample("EPSILON")
      let g = sample("GAMMA")
      for session in [d, e, g, a] {
        m.focus(session)
        try await Task.sleep(for: .milliseconds(300))
        _ = getFeed(session)
      }
      let again = getFeed(a)
      print("eviction", oldMark, again.reading as Any)
      guard again.reading?.id == oldMark.id else { exit(17) }
      host.rootView = Desk(model: m).frame(width: 920, height: 720).background(Color.white)
        .environment(\.colorScheme, .light)
      try await Task.sleep(for: .milliseconds(300))
      let slim = getFeed(a)
      print("resize", slim.reading as Any)
      if !functional { try capture("slim") }
      guard slim.reading?.id == oldMark.id else { exit(18) }
      let image = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 768, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0)!
      let data = image.representation(using: .png, properties: [:])!
      let thumbnail = await ThumbnailStore.decode(data, key: "fixture", pixels: 560)
      precondition(
        thumbnail != nil && thumbnail === ThumbnailStore.lookup("fixture")
          && thumbnail!.size.width <= 560)
      let code = (0..<(functional ? 12 : 300)).map { "let x\($0) = 100 // comment" }.joined(separator: "\n")
      if functional {
        let body = RichReply.highlight(code)
        precondition(!body.runs.isEmpty && RichReply.highlight(code) == body)
      } else {
        let t = DispatchTime.now().uptimeNanoseconds
        let body = RichReply.highlight(code)
        let next = DispatchTime.now().uptimeNanoseconds
        var check = 0
        for _ in 0..<100 { check += RichReply.highlight(code).runs.count }
        let done = DispatchTime.now().uptimeNanoseconds
        precondition(check == body.runs.count * 100)
        print("300 lines cold ms", Double(next - t) / 1e6, "warm mean ms", Double(done - next) / 1e8)
      }
      // Use a separate Chat and mount Activity before the output arrives.
      // A stale snapshot would leave the preview showing only "pwd".
      let task = Chat(.codex, Session(id: "task", title: "测试", cwd: "/tmp"), "/tmp")
      task.running = true
      task.activeTurn = "t"
      task.event("item/started", [
        "threadId": "task", "turnId": "t",
        "item": ["id": "cmd", "type": "commandExecution", "command": "pwd", "status": "inProgress"]
      ], nil)
      let inspector = NSHostingView(rootView:
        InspectorPane(chat: task, selection: .constant(.activity)).frame(width: 360, height: 440))
      w.contentView = inspector
      w.setContentSize(NSSize(width: 360, height: 440))
      try await Task.sleep(for: .milliseconds(240))
      let original = try capture("activity-before", view: inspector)
      task.event("item/commandExecution/outputDelta", [
        "threadId": "task", "turnId": "t", "itemId": "cmd", "delta": "/tmp/tandem-stdout"
      ], nil)
      task.flushText()
      try await Task.sleep(for: .milliseconds(180))
      let updated = try capture("activity-after", view: inspector)
      precondition(original != updated, "visible Activity preview did not update")
      precondition(task.commandOutput.value == 1 && task.lines.last?.text.hasSuffix("tandem-stdout") == true)
      print("PASS visible Activity preview updated on command output")
      task.close()
      print("PASS timeline")
    #endif

    w.orderOut(nil)
  }
}
