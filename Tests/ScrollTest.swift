import SwiftUI

#if LIVE
  @testable import TandemCore
#endif

// A deterministic input trace, not a display FPS measurement. The layout
// timer covers the NSClipView move plus synchronous layout/display. The step
// timer also catches work queued between steps (including timer jitter).
@main struct ScrollTest {
  @MainActor private static func prepareWindow(_ window: NSWindow) {
    if CommandLine.arguments.contains("--headless") {
      window.contentView?.layoutSubtreeIfNeeded()
    } else {
      window.orderFront(nil)
    }
  }

  static func checkPrefetchBudget() {
    func budget(_ remaining: Double, _ step: Double, moving: Bool = true) -> Double {
      StreamViewport.prefetchBudget(moving: moving, remaining: remaining, step: step, height: 800)
    }
    let normal = budget(400, 100)
    let urgent = budget(399, 100)
    precondition(normal == budget(120, 20) && normal == budget(650, 250))
    precondition(normal == budget(0, 1_600) && normal == budget(0, 0))
    precondition(urgent > normal && urgent <= 0.003)
    precondition(budget(0, 100, moving: false) == budget(800, 0, moving: false))

    // The same refresh can leave different slack after visible clients run.
    var frame = PrefetchFrame()
    let target = 1.0 + 1.0 / 120
    precondition(frame.admit(deadline: target, now: 1))
    precondition(frame.stop > 1 + urgent && frame.stop < target)
    precondition(frame.admit(deadline: target, now: target - 0.003))
    precondition(abs(frame.stop - (target - 0.002)) < 0.000001)
    precondition(!frame.admit(deadline: target, now: target - 0.001))
    precondition(!frame.admit(deadline: 2, now: 2.001))
    precondition(frame.admit(deadline: 3, now: 3) && frame.stop == 3)
    precondition(!frame.admit(deadline: 4, now: 4))
    precondition(frame.admit(deadline: nil, now: 5) && frame.stop == .infinity)
    precondition(!frame.admit(deadline: 6, now: 6))
    precondition(!frame.admit(deadline: 7, now: 7))
  }

  // AppKit may end an implicit run loop after a scroll event delivered to
  // an unordered window. Keep it alive through the cancellation check.
  @MainActor static func main() {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    Task { @MainActor in
      do {
        try await run()
        exit(0)
      } catch {
        print("FAIL", error)
        exit(1)
      }
    }
    app.run()
  }

  @MainActor static func run() async throws {
    checkPrefetchBudget()
    let app = NSApplication.shared
    UserDefaults.standard.set(1, forKey: "Tandem.recents.visibility")
    let root = URL(fileURLWithPath: CommandLine.arguments[1])
    #if SCROLL_TEST
      if CommandLine.arguments.contains("--headless") {
        try await checkInteraction(root)
        precondition(app.windows.allSatisfy { !$0.isVisible })
        print("PASS headless scroll replay complete")
        return
      }
      if CommandLine.arguments.contains("--resources") {
        try await checkResources(root)
        precondition(app.windows.allSatisfy { !$0.isVisible })
        return
      }
    #endif
    let suite = ProcessInfo.processInfo.environment["TANDEM_CI_SUITE"]
    if suite == "functional" {
      try await checkInteraction(root)
      return
    }
    let chat = Chat(.codex, Session(id: "demo", title: "demo", cwd: root.path), root.path)
    chat.ready = true
    chat.opened = true
    let m = Model()
    m.storage = root.appendingPathComponent("test.plist")
    m.chat = chat
    m.tabs = [chat]
    // Include the production bookmark update path in the scroll probes.
    chat.readingStore = m.readingStore
    m.readingStore.clear()
    m.selected = .codex
    let deep = CommandLine.arguments.contains("--deep")
    let short = CommandLine.arguments.contains("--short")
    if deep {
      // Distinct turn IDs keep adjacent tool calls in separate groups. Start
      // near the front so a changed height has a long suffix of offsets.
      chat.lines = (0..<30_000).map { i in
        if i < 2_000 {
          return Line(id: "dense\(i)/cmd", kind: .tool, text: "pwd", label: "终端")
        }
        return Line(id: "past\(i)/reply", kind: .agent, text: "历史 \(i)")
      }
    }
    func add(_ kind: Line.Kind, _ text: String, _ id: String) {
      chat.lines.append(Line(id: id, kind: kind, text: text))
    }
    for i in 0..<(deep ? 0 : 100) {
      add(.user, "测试对话 \(i)", "user\(i)")
      add(.tool, "abc", "tool\(i)")
      add(
        .agent,
        """
        ### 第 \(i) 轮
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
        """, "rich\(i)")
    }
    if short && !deep {
      for i in 0..<100 {
        add(.agent, "接下来看看修改的效果，确认图片和表格的位置是否正确。第 \(i) 次", "progress\(i)")
        add(.tool, "abc", "toolB\(i)")
      }
    }
    let height: CGFloat = deep ? 1_000 : 720
    let host = NSHostingView(rootView: Desk(model: m).frame(width: 1110, height: height))
    let w = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1110, height: height), styleMask: .borderless,
      backing: .buffered, defer: false)
    w.contentView = host
    w.alphaValue = 0
    prepareWindow(w)
    @MainActor func active(_ v: NSView) -> FeedScroll? {
      if let f = v as? FeedScroll { return f }
      for sub in v.subviews { if let f = active(sub) { return f } }
      return nil
    }
    func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
    func report(_ title: String, _ arr: [Double]) {
      let t = arr.sorted()
      print(
        title, "p50,p95,p99,max",
        [0.5, 0.95, 0.99, 1].map { String(format: "%.2f", t[Int(ceil($0 * Double(t.count))) - 1]) },
        ">8,16", t.filter { $0 > 8.34 }.count, t.filter { $0 > 16.67 }.count)
    }
    try await Task.sleep(for: .milliseconds(1400))
    let f = active(host)!
    var failures = 0
    var allLayout = [Double]()
    if deep {
      #if SCROLL_TEST
        precondition(f.cachedSliceCount == 0)
        print("PASS 28,000 settled short replies, retained slice scanners", f.cachedSliceCount)
      #endif
      f.contentView.scroll(to: NSPoint(x: 0, y: 24_000))
      f.reflectScrolledClipView(f.contentView)
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(450))
      precondition(f.visibleIDs.count >= 10 && f.visibleIDs.allSatisfy { $0.hasPrefix("m/dense") })
    }
    print(deep ? "30k history, dense tools" : short ? "short progress and tools" : "Markdown, tables and code")
    print(
      "ready", f.y, f.maximum, f.documentView!.subviews.count, w.screen?.maximumFramesPerSecond ?? 0
    )
    func run(_ name: String, _ n: Int, _ delta: CGFloat, _ wait: Double, reverse: Bool = false) async throws {
      var costs = [Double]()
      var late = [Double]()
      var total = [Double]()
      var first = [Double]()
      var slow = [(step: Int, move: Double, layout: Double, display: Double)]()
      var missed = 0
      var checked = 0
      var drift = 0
      var peak = 0
      #if SCROLL_TEST
        let misses = f.scrollMisses, mounts = f.scrollMounts
        var holes = 0
        var overlaps = 0
        var delayedDrift = 0
        func snapshot() -> [String: CGRect] {
          peak = max(peak, f.documentView!.subviews.count)
          let y = f.y
          let frames = f.visibleFrames.mapValues { $0.offsetBy(dx: 0, dy: -y) }
          let ordered = frames.values.sorted { $0.minY < $1.minY }
          guard let first = ordered.first, let last = ordered.last else {
            missed += 1
            return frames
          }
          // Allow the fixed leading inset, footer and largest natural gap (21 pt).
          let bottom = f.contentView.bounds.height + min(0, f.maximum - y - f.footer)
          if first.minY > max(22, 63 - y) || last.maxY < bottom - 22 { holes += 1 }
          for (a, b) in zip(ordered, ordered.dropFirst()) {
            if b.minY < a.maxY { overlaps += 1 }
            if b.minY - a.maxY > 22 { holes += 1 }
          }
          return frames
        }
        func shifted(_ before: [String: CGRect], _ after: [String: CGRect], by dy: CGFloat) -> Bool {
          var shared = false
          for (id, frame) in before {
            if let current = after[id] {
              shared = true
              if abs(current.minY - frame.minY + dy) > 1.5 { return true }
            } else if frame.maxY - dy > 1.5 && frame.minY - dy < f.contentView.bounds.height - 1.5 {
              return true
            }
          }
          return !shared
        }
        var previous = snapshot()
      #else
        let holes = 0, overlaps = 0, delayedDrift = 0
      #endif
      for i in 0..<n {
        let prev = f.documentView!.subviews.filter { $0.frame.intersects(f.contentView.bounds) }.map
        { ($0, $0.frame.minY - f.y) }
        let start = now()
        let direction: CGFloat = reverse && (i / 6) % 2 == 1 ? -1 : 1
        let dy = direction * delta * (i % 3 == 2 ? 3 : 1)
        let origin = f.y
        let next = max(0, min(f.maximum, origin + dy))
        f.contentView.scroll(to: NSPoint(x: 0, y: next))
        f.reflectScrolledClipView(f.contentView)
        let moved = now()
        host.layoutSubtreeIfNeeded()
        let laidOut = now()
        host.displayIfNeeded()
        let finish = now()
        if i == 0 {
          first = [moved - start, laidOut - moved, finish - laidOut, finish - start]
        }
        if finish - start > 8.34 {
          slow.append((i, moved - start, laidOut - moved, finish - laidOut))
        }
        // Preserve the original surviving-host check in addition to stable IDs.
        var unstable = false
        if let a = prev.first(where: {
          $0.0.superview != nil && $0.0.frame.intersects(f.contentView.bounds)
        }), next > 2, f.y < f.maximum - 2 {
          checked += 1
          unstable = abs(a.0.frame.minY - f.y - a.1 + dy) > 1.5
        }
        #if SCROLL_TEST
          let immediate = snapshot()
          if next > 2, f.y < f.maximum - 2, shifted(previous, immediate, by: next - origin) {
            unstable = true
          }
        #else
          peak = max(peak, f.documentView!.subviews.count)
          if f.visibleIDs.isEmpty { missed += 1 }
        #endif
        if unstable { drift += 1 }
        costs.append(moved - start)
        total.append(finish - start)
        try await Task.sleep(for: .milliseconds(max(0.1, wait - (now() - start))))
        late.append(now() - start)
        #if SCROLL_TEST
          // Catch remeasurement or speculative work between two input events.
          previous = snapshot()
          if shifted(immediate, previous, by: 0) { delayedDrift += 1 }
        #endif
      }
      if missed != 0 || drift != 0 || checked < n / 2 || peak > 110
        || holes != 0 || overlaps != 0 || delayedDrift != 0 {
        failures += 1
      }
      print(
        "==", name, n, "checked", checked, "gap", missed, "drift", drift, "hosts",
        f.documentView!.subviews.count, "peak", peak, "holes", holes, "overlaps", overlaps,
        "delayed drift", delayedDrift)
      print("first", name, "move/layout/display/total ms", first.map { String(format: "%.2f", $0) })
      #if SCROLL_TEST
        print("foreground mounts", name, f.scrollMounts - mounts, "rows across",
          f.scrollMisses - misses, "scrolls")
      #endif
      for spike in slow.prefix(5) {
        print("slow", name, spike.step, "move/layout/display ms",
          [spike.move, spike.layout, spike.display].map { String(format: "%.2f", $0) })
      }
      report("move", costs)
      allLayout += total
      report("layout", total)
      report("cadence", late)
    }
    #if SCROLL_TEST
      f.resetScrollProbe()
    #endif
    if deep {
      try await run("dense-up", 120, -64, 8.33)
      try await run("reverse", 240, -88, 8.33, reverse: true)
      try await run("dense-return", 120, 64, 8.33)
    } else {
      try await run("up", 180, -32, 8.33)
      try await run("return", 180, 32, 8.33)
      try await run("fling", 60, -115, 16.67)
      try await run("return2", 60, 115, 16.67)
    }
    report("combined", allLayout)
    #if SCROLL_TEST
      f.reportScrollProbe()
    #endif
    // Exercise an actual jump outside the prepared range, followed by
    // a live append while the user is reading older history.
    f.contentView.scroll(to: NSPoint(x: 0, y: f.maximum / 3))
    f.reflectScrolledClipView(f.contentView)
    host.layoutSubtreeIfNeeded()
    guard let anchor = f.reading, !f.visibleIDs.isEmpty else { exit(26) }
    chat.running = true
    add(.agent, "追加的流式内容", "stream")
    for _ in 0..<10 {
      chat.lines[chat.lines.count - 1].text += " 更新中"
      try await Task.sleep(for: .milliseconds(16))
    }
    try await Task.sleep(for: .milliseconds(300))
    guard let current = f.reading, current.id == anchor.id,
      abs(current.offset - anchor.offset) < 2, !f.visibleIDs.isEmpty, f.stamp == chat.revision
    else {
      print("Lost reading position after jump", anchor, f.reading as Any)
      exit(27)
    }
    #if SCROLL_TEST
      f.verifyOffsets()
    #endif
    w.orderOut(nil)
    if !short && !deep && suite != "performance" { try await checkInteraction(root) }
    if failures > 0 { exit(28) }
    print("PASS scroll coverage, stable rows, direction changes, stream while reading")
  }

  #if SCROLL_TEST
    // A row offset can remain unchanged while the actual text jumps. Keep
    // the native clip view attached for scroll callbacks, never order it in.
    @MainActor static func checkLiveReflow(_ root: URL) async throws {
      let chat = Chat(.codex, Session(id: "layout", title: "fixture", cwd: root.path), root.path)
      chat.ready = true
      chat.opened = true
      chat.historyReady = true
      chat.running = true
      chat.activeTurn = "t"
      let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 370),
        styleMask: .borderless, backing: .buffered, defer: true)
      let feed = FeedScroll(chat, saved: nil)
      window.contentView = feed
      let control = ReturnControl()
      defer { window.contentView = nil; chat.close() }
      func draw() {
        feed.layoutSubtreeIfNeeded()
        feed.verifyOffsets()
        precondition(!window.isVisible)
      }
      func update(_ text: String? = nil) {
        if let text { chat.upsert(Line(id: "t/live", kind: .agent, text: text)) }
        feed.update(Timeline(chat: chat, pending: nil, arriving: nil, phase: chat.running ? .working : .done,
          jump: 0, footer: 72, follow: .constant(false), returnControl: control)) { _ in }
        draw()
        precondition(feed.stamp == chat.revision)
      }
      func append(_ delta: String) {
        chat.event("item/agentMessage/delta", ["threadId": "layout", "turnId": "t",
          "itemId": "live", "delta": delta], nil)
        chat.flushText()
        update()
      }
      func textView(_ node: NSView, token: String) -> SelectionView? {
        if let text = node as? SelectionView, text.string.contains(token) { return text }
        for child in node.subviews where !child.isHidden {
          if let text = textView(child, token: token) { return text }
        }
        return nil
      }
      func line(_ token: String) throws -> (y: CGFloat, first: String) {
        guard let text = textView(feed, token: token), let manager = text.layoutManager else {
          throw Issue("Missing reading text \(token)")
        }
        if text.isCode { precondition(text.position == nil) }
        if text.isTable { precondition((text.position == nil) == chat.running) }
        let source = text.string as NSString
        let glyph = manager.glyphIndexForCharacter(at: source.range(of: token).location)
        var range = NSRange()
        let rect = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &range)
        // Compare ink bounds, independent of a paragraph's spacing.
        let ink = text.isTable ? manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1),
          in: text.textContainer!) : rect
        let frame = text.convert(ink.offsetBy(dx: 0, dy: text.textContainerOrigin.y), to: feed.contentView)
        let first = manager.characterIndexForGlyph(at: range.location)
        return (frame.minY, source.substring(with: NSRange(location: first, length: min(16, source.length - first))))
      }
      var inset: CGFloat = 4
      @discardableResult func read(_ token: String) throws -> String {
        let start = try line(token)
        feed.contentView.scroll(to: NSPoint(x: 0, y: start.y + inset))
        feed.reflectScrolledClipView(feed.contentView)
        draw()
        precondition(feed.reading != nil)
        return start.first
      }
      var drift: CGFloat = 0
      func check(_ token: String) throws {
        drift = max(drift, abs(try line(token).y - feed.y + inset))
        guard drift < 1, feed.reading != nil else { throw Issue("Reading \(token) moved by \(drift) pt") }
      }
      let paragraph = (0..<350).map { "word\($0) abc " }.joined()
      update("**" + paragraph + "done")
      let first = try read("word180")
      append("**")
      try check(first)
      for _ in 0..<6 {
        append(" continued")
        try check(first)
      }
      // A new upward gesture must supersede the old cached character.
      let next = try read("word120")
      append("🙂")
      window.setContentSize(NSSize(width: 480, height: 370))
      draw()
      try check(next)
      // A same-length correction has no matching text. Its old character
      // offset would jump several screens into this wider replacement.
      let originalY = feed.y
      let length = textView(feed, token: next)!.textStorage!.length
      update(String(repeating: "W", count: length))
      precondition(feed.reading != nil && abs(feed.y - originalY) < 1)
      precondition(feed.returnToLatest())
      let code = (0..<100).map { "let value_\($0) = \($0) // 中文测试\n" }.joined()
      update(paragraph + "\n```swift\n" + code)
      try read("let value_50 ")
      window.setContentSize(NSSize(width: 432, height: 370))
      draw()
      try check("let value_50 ")
      append("let more = 0\n")
      try check("let value_50 ")
      precondition(feed.returnToLatest())
      append("let last = 1\n")
      precondition(feed.reading == nil && abs(feed.y - feed.maximum) < 1)
      func table(_ count: Int) -> String {
        "| 名称 | 数量 |\n| --- | --- |\n" + (0..<count).map { "| 项\($0) | \($0) |\n" }.joined()
      }
      for token in ["名称", "项32"] {
        update(table(63))
        try read(token)
        append("| 项63 | 63 |\n")
        try check(token)
        precondition(feed.returnToLatest())
      }
      update(table(51))
      inset = -6 // The top edge crosses the cell padding.
      try read("项32")
      chat.running = false
      update()
      try check("项32")
      await Task.yield()
      draw()
      try check("项32")
      print("PASS live Markdown, gesture change, code, table threshold, settlement and return, drift pt", drift)
    }

    @MainActor static func checkResources(_ root: URL) async throws {
      try await checkLiveReflow(root)
      let chat = Chat(.codex, Session(id: "drag", title: "drag", cwd: root.path), root.path)
      chat.opened = true
      chat.ready = true
      chat.historyReady = true
      chat.lines = (0..<2_000).map { Line(id: "t/\($0)", kind: .agent, text: "行 \($0)") }
      let mark = FeedScroll.Anchor(id: "a/t/500/0", offset: 3, owner: chat.id)
      let feed = FeedScroll(chat, saved: mark)
      func draw(_ width: CGFloat, footer: CGFloat = 88) {
        feed.frame = CGRect(x: 0, y: 0, width: width, height: 400)
        feed.update(Timeline(chat: chat, pending: nil, arriving: nil, phase: .idle,
          jump: 0, footer: footer, follow: .constant(false))) { _ in }
        feed.layoutSubtreeIfNeeded()
        feed.verifyOffsets()
        guard let reading = feed.reading else { preconditionFailure("Lost drag anchor") }
        precondition(reading.id == mark.id && abs(reading.offset - mark.offset) < 2)
      }
      draw(640)
      let initial = feed.fullOffsetPasses
      feed.viewWillStartLiveResize()
      for i in 0..<10 { draw(620 - CGFloat(10 * i), footer: 88 + CGFloat(i)) }
      precondition(feed.fullOffsetPasses == initial, "Drag scanned offscreen estimates")
      chat.lines[1] = Line(id: "t/1", kind: .user, text: "改变行距")
      draw(500)
      let revised = feed.fullOffsetPasses
      draw(510)
      precondition(feed.fullOffsetPasses == revised)
      feed.viewDidEndLiveResize()
      draw(520)
      precondition(feed.fullOffsetPasses == revised, "Non-live width change scanned offscreen estimates")

      func finish() async throws {
        for _ in 0..<500 {
          if !RichReply.workerBusy { return }
          try await Task.sleep(for: .milliseconds(2))
        }
        precondition(!RichReply.workerBusy)
      }
      let old = FeedScroll(chat, saved: nil)
      let cancelled = ["离开页面后取消", "离开页面后清队列"]
      RichReply.prefetch(cancelled, owner: old)
      old.detach()
      try await finish()
      for text in cancelled { precondition(!RichReply.warmed(text, inline: text)) }
      let shared = "切换页面时复用同一解析"
      RichReply.prefetch([shared], owner: old)
      RichReply.prefetch([shared], owner: feed)
      old.detach()
      try await finish()
      precondition(RichReply.warmed(shared, inline: shared))
      feed.detach()
      print("PASS live and non-live widths / no resize scans, reader position, reprojection, prefetch cancellation and handoff")
    }
  #endif

  @MainActor static func checkInteraction(_ root: URL) async throws {
    #if SCROLL_TEST
      try await checkParagraphPrefetch()
      try await checkResources(root)
      try await checkReflow(root)
    #endif
    try await checkOverflow()
    try await ReadingStoreChecks.run(root)
    try await checkReading(root)
    #if SCROLL_TEST
      try await checkReplacement(root)
      try await checkRenumberedHistory(root)
    #endif
  }

  #if SCROLL_TEST
    @MainActor private static func checkParagraphPrefetch() async throws {
      let cache = ParagraphPrefetch()
      let width: CGFloat = 560
      let style = ReadingPreferences.shared.style
      let body = String(repeating: "下一屏 Swift 文字与数字 123。", count: 54) + "é"
      let candidates = (0..<7).map { (id: "p\($0)", text: body) }
      cache.prepare(candidates, width: width)
      await cache.waitForHistoryLayouts()
      guard cache.preparedCount == 5,
        let ready = cache.take("p0", text: body, width: width, style: style) else {
        throw Issue("Missing prepared history paragraph")
      }
      let value = ReplyTypography.prose(body, width: width)
      let coordinator = SelectableRun.Coordinator()
      guard let view = ready.take(value, coordinator: coordinator),
        view.usedPreparedStorage, view.preparedLength == value.length,
        view.textContainer?.containerSize.width == width, coordinator.source === value,
        SourceText.identical(view.string, body) else {
        throw Issue("History text storage was not handed off intact")
      }
      var changed = style
      changed.bodySize += 1
      precondition(ready.take(value, coordinator: coordinator) == nil)
      precondition(cache.take("p0", text: body, width: width, style: style) == nil)
      precondition(cache.take("p1", text: String(body.dropLast()) + "e\u{301}", width: width, style: style) == nil)
      precondition(cache.take("p2", text: body, width: width + 1, style: style) == nil)
      precondition(cache.take("p3", text: body, width: width, style: changed) == nil)
      precondition(cache.preparedCount == 1)
      cache.prepare([("quote", "  > " + body), ("list", "1. " + body), ("multiline", body + "\n" + body),
        ("rich", "**" + body + "**"), ("other", body)], width: width)
      precondition(cache.take("p4", text: body, width: width, style: style) == nil)
      await cache.waitForHistoryLayouts()
      precondition(cache.preparedCount == 1 && cache.take("other", text: body, width: width, style: style) != nil)
      let large = String(repeating: "a", count: 32 * 1024)
      cache.prepare([("large", large), ("over", large), ("small", "x"), ("oversize", large + "x")], width: width)
      precondition(cache.count == 1)
      cache.reset()
      precondition(cache.count == 0 && cache.preparedCount == 0)
      print("PASS history prelayout: 5 ready / \(view.preparedLength) UTF16 handed off / \(view.handoffMS) ms / replay, edit, width, style, reversal rejected")
    }

    @MainActor private static func checkShortJump(_ feed: FeedScroll, chat: Chat) async throws {
      // Use the same TextKit search hits as the find bar. Keep the window
      // unordered so its display link falls back to the normal timer.
      feed.allowOffscreenJumps = true
      defer { feed.allowOffscreenJumps = false }
      let origin = feed.y
      let responder = feed.window?.firstResponder
      guard let target = chat.lines.firstIndex(where: { line in
        guard let frame = feed.visibleFrames["a/\(line.id)/0"] else { return false }
        return (250...390).contains(frame.minY - origin)
      }) else { throw Issue("Missing nearby search fixture") }
      let row = "a/\(chat.lines[target].id)/0"
      let query = "#\(target)!"
      let matches = try TranscriptMatches.scan(query, count: chat.lines.count) { i in
        (chat.lines[i].id, chat.lines[i].text)
      }
      guard let hit = matches.selected, Timeline.reveal(hit, query: query, in: chat) else {
        throw Issue("Missing nearby search result")
      }
      if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || NSWorkspace.shared.isVoiceOverEnabled {
        guard !feed.shortJumpActive, let rect = feed.visibleFrames[row], abs(rect.minY - feed.y - 84) < 2
        else { throw Issue("Accessible search did not land immediately") }
        return
      }
      guard feed.shortJumpActive, abs(feed.y - origin) < 1 else { throw Issue("Short search jumped instantly") }
      try await Task.sleep(for: .milliseconds(380))
      guard !feed.shortJumpActive, let rect = feed.visibleFrames[row],
        abs(rect.minY - feed.y - 84) < 2, feed.window?.firstResponder === responder
      else { throw Issue("Short search did not settle at the result") }

      feed.contentView.scroll(to: NSPoint(x: 0, y: origin))
      feed.reflectScrolledClipView(feed.contentView)
      guard Timeline.reveal(hit, query: query, in: chat), feed.shortJumpActive,
        let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
          wheel1: 28, wheel2: 0, wheel3: 0) else { throw Issue("Missing interruptible search") }
      wheel.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
      let until = ContinuousClock.now.advanced(by: .milliseconds(300))
      while feed.shortJumpActive && feed.y <= origin && ContinuousClock.now < until {
        try await Task.sleep(for: .milliseconds(2))
      }
      wheel.timestamp = DispatchTime.now().uptimeNanoseconds
      guard feed.y > origin, feed.shortJumpActive, let event = NSEvent(cgEvent: wheel) else {
        throw Issue("No intermediate search frame")
      }
      feed.scrollWheel(with: event)
      guard !feed.shortJumpActive else { throw Issue("Wheel did not stop search animation") }
      try await Task.sleep(for: .milliseconds(320))
      guard let settled = feed.visibleFrames[row], settled.minY - feed.y > 86 else {
        throw Issue("Cancelled search reclaimed the viewport")
      }
      print("PASS short search settles, respects focus and yields immediately to the wheel")
    }
  #endif

  // Recreate the model, chat and native scroll view. Deliberately keep this
  // chat inactive on disk, so restore() cannot open a live server connection.
  @MainActor static func checkReading(_ root: URL) async throws {
    let setting = "Tandem.restoreReading"
    let previous = UserDefaults.standard.object(forKey: setting)
    defer { UserDefaults.standard.set(previous, forKey: setting) }
    UserDefaults.standard.set(true, forKey: setting)
    #if SCROLL_TEST
      try await checkPendingReturn(root)
    #endif
    let model = Model()
    model.storage = root.appendingPathComponent("reader.plist")
    let chat = Chat(.codex, Session(id: "reader", title: "reader", cwd: root.path), root.path)
    chat.ready = true
    chat.opened = true
    chat.historyReady = true
    chat.draft = "独立草稿"
    chat.lines = (0..<100).map { i in
      Line(id: "t\(i)/reply", kind: .agent, text: "只存在于内存的消息 #\(i)!")
    }
    model.register(chat)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
      styleMask: .borderless, backing: .buffered, defer: false)
    window.alphaValue = 0
    defer { window.orderOut(nil) }
    @MainActor func display(_ c: Chat) async throws -> FeedScroll {
      let control = ReturnControl()
      let host = NSHostingView(rootView: Timeline(chat: c, pending: nil, arriving: nil,
        phase: .idle, jump: 0, footer: 88, follow: .constant(true), returnControl: control)
        .frame(width: 800, height: 600))
      window.contentView = host
      prepareWindow(window)
      host.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(250))
      guard let feed = control.scroll else { throw Issue("Missing transcript") }
      return feed
    }
    let first = try await display(chat)
    first.contentView.scroll(to: NSPoint(x: 0, y: first.maximum - 1500))
    first.reflectScrolledClipView(first.contentView)
    try await Task.sleep(for: .milliseconds(100))
    let key = "Codex/reader"
    guard let before = first.reading, model.save(), let mark = ReadingStore(model.storage).position(key),
      mark.row == before.id, abs(mark.offset - before.offset) < 2 else {
      throw Issue("Reading bookmark did not survive disk roundtrip")
    }
    let disk = try Data(contentsOf: model.readingStore.file)
    let records = try PropertyListSerialization.propertyList(from: disk, format: nil)
      as? [String: [String: Any]]
    guard let fields = records?[key]?.keys, records?.count == 1,
      Set(fields) == ["row", "offset", "touched"] else {
      throw Issue("Unexpected content in the reading store")
    }
    #if SCROLL_TEST
      // Finish an AppKit resize while suspended, without a content change
      // or a second layout notification after reopening the workspace.
      let frame = first.frame
      guard let width = first.visibleHost(before.id)?.frame.width else { throw Issue("Missing reading row") }
      let metrics = first.onMetrics
      var passes = 0
      first.onMetrics = { y, maximum, height in
        passes += 1
        metrics?(y, maximum, height)
      }
      model.setWorkspaceSuspended(true)
      // Resize the reading column itself by 120 pt, excluding unused window margins.
      let column = min(frame.width - 48, ReadingPreferences.shared.style.column)
      guard width == column else { throw Issue("Unexpected reply width") }
      first.setFrameSize(NSSize(width: column + 48 - 120, height: frame.height))
      first.layoutSubtreeIfNeeded()
      guard passes == 0, first.visibleHost(before.id)?.frame.width == width else {
        throw Issue("Resized a suspended transcript")
      }
      model.setWorkspaceSuspended(false)
      first.resumeDisplay()
      guard passes == 1, first.visibleHost(before.id)?.frame.width == width - 120,
        let resumed = first.reading, resumed.id == before.id, abs(resumed.offset - before.offset) < 2
      else { throw Issue("Hidden resize failed to restore the row width and anchor in one layout") }
      first.onMetrics = metrics
      first.frame = frame
      first.layoutSubtreeIfNeeded()
      print("PASS hidden resize, single resume layout and preserved reading anchor")
    #endif
    let restarted = Model()
    restarted.storage = model.storage
    restarted.restore()
    guard let reopened = restarted.tabs.first, reopened.id != chat.id,
      reopened.draft == chat.draft else { throw Issue("Missing restored draft") }
    reopened.opened = true
    reopened.lines = Array(chat.lines.suffix(5))
    var second = try await display(reopened)
    precondition(second.reading == nil)
    // The preview can include the target but be too short to scroll.
    // Losing the pending anchor here would pin the full page to the end.
    guard let preview = chat.lines.first(where: { "a/" + $0.id + "/0" == before.id }) else {
      throw Issue("Expected a stable reply anchor")
    }
    reopened.lines = [preview]
    try await Task.sleep(for: .milliseconds(150))
    guard second.maximum == 0, second.visibleIDs.contains(before.id) else {
      throw Issue("Missing single-row bookmark preview")
    }
    // Simulate the clip bounds while a trackpad pull is springing back.
    // No real content moved, so neither edge can cancel the pending restore.
    for y: CGFloat in [-24, -48, -10, 0, 32, 0] {
      second.contentView.setBoundsOrigin(NSPoint(x: 0, y: y))
      second.reflectScrolledClipView(second.contentView)
      guard second.reading == nil, let pending = restarted.readingStore.position(key),
        pending.row == mark.row, pending.offset == mark.offset else {
        throw Issue("Elastic preview movement overwrote the pending bookmark")
      }
    }
    guard let end = chat.lines.firstIndex(where: { $0.id == preview.id }) else {
      throw Issue("Missing fixture row")
    }
    reopened.lines = Array(chat.lines[...end])
    try await Task.sleep(for: .milliseconds(150))
    guard second.maximum > 0, second.visibleIDs.contains(before.id),
      second.reading?.id != before.id else { throw Issue("Expected a clamped partial preview") }
    for y in [second.maximum + 24, second.maximum] {
      second.contentView.setBoundsOrigin(NSPoint(x: 0, y: y))
      second.reflectScrolledClipView(second.contentView)
      guard let pending = restarted.readingStore.position(key),
        pending.row == mark.row, pending.offset == mark.offset else {
        throw Issue("Bottom bounce dropped the clamped bookmark")
      }
    }
    // Evict while the bookmark is clamped. A replacement feed must still
    // consult the disk bookmark instead of retaining the temporary top row.
    window.contentView = nil
    second = try await display(reopened)
    reopened.lines = chat.lines
    reopened.ready = true
    reopened.historyReady = true
    try await Task.sleep(for: .milliseconds(300))
    guard let after = second.reading, after.id == before.id,
      abs(after.offset - before.offset) < 2 else { throw Issue("Lost bookmark on delayed load") }
    Timeline.find("#25!", in: reopened)
    try await Task.sleep(for: .milliseconds(200))
    precondition(second.visibleIDs.contains("a/t25/reply/0"))
    #if SCROLL_TEST
      try await checkShortJump(second, chat: reopened)
      // A scroll has already requested a page. Repeated presentation must
      // not rescan the same lines or finish the query before that page.
      let scans = second.searchScans
      var failures = 0
      reopened.earlier = "pending-page"
      reopened.loadingOlder = true
      Timeline.find("未加载的消息", in: reopened) { failures += 1 }
      for _ in 0..<8 {
        second.resumeDisplay()
        await second.waitForSeek()
      }
      guard second.searchScans == scans + 1, failures == 0 else {
        throw Issue("Repeated a pending search while waiting for history")
      }
      // A different query on that exact revision still gets a scan. Its
      // literal fallback becomes eligible when the page returns no rows.
      Timeline.find("#72!", in: reopened, snippet: "其他上下文 #72!") { failures += 1 }
      await second.waitForSeek()
      guard second.searchScans == scans + 2, !second.visibleIDs.contains("a/t72/reply/0") else {
        throw Issue("Skipped a replacement query or used a fallback before paging finished")
      }
      reopened.earlier = ""
      reopened.loadingOlder = false
      second.resumeDisplay()
      await second.waitForSeek()
      guard failures == 0, second.visibleIDs.contains("a/t72/reply/0") else {
        throw Issue("Search did not resume after an unchanged page")
      }
      print("PASS one scan per pending page revision, replacement and unchanged page completion")
    #endif
    // Same word in two replies and twice in one fence. The excerpt must
    // select the earlier message and the actual line deep within the block.
    let source = (0..<120).map { i in
      "let sample\(i) = " + (i == 3 || i == 96 ? "repeatedHit" : "0")
    }.joined(separator: "\n")
    reopened.lines.insert(Line(id: "code/reply", kind: .agent, text: "```swift\n" + source + "\n```"), at: 0)
    reopened.lines.append(Line(id: "new/reply", kind: .agent, text: "repeatedHit"))
    Timeline.find("repeatedHit", in: reopened, snippet: "…let sample96 = repeatedHit…")
    try await Task.sleep(for: .milliseconds(300))
    #if SCROLL_TEST
      @MainActor func code(_ node: NSView) -> SelectionView? {
        if let text = node as? SelectionView, text.isCode { return text }
        for child in node.subviews { if let view = code(child) { return view } }
        return nil
      }
      guard let host = second.visibleHost("a/code/reply/0"), let text = code(host),
        let manager = text.layoutManager, let container = text.textContainer else {
        throw Issue("Search selected the wrong message")
      }
      let range = (text.string as NSString).range(of: "sample96")
      precondition(range.location != NSNotFound)
      let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
      let rect = manager.boundingRect(forGlyphRange: glyphs, in: container)
        .offsetBy(dx: text.textContainerOrigin.x, dy: text.textContainerOrigin.y)
      precondition(text.visibleRect.intersects(rect), "Matched line outside visible code")
      var hits = try TranscriptMatches.scan("repeatedHit", count: reopened.lines.count) { i in
        let line = reopened.lines[i]
        return (line.id, line.text)
      }
      precondition(hits.hits.count == 3)
      let selectedWord = (text.string as NSString).range(of: "repeatedHit", options: .backwards)
      text.setSelectedRange(selectedWord)
      guard let seed = Timeline.findSelection(text, in: reopened), seed.term == "repeatedHit",
        seed.offset == hits.hits[1].range.location else { throw Issue("Find lost the selected code occurrence") }
      hits.select(seed)
      precondition(hits.index == 1)
      hits.move(-1)
      let responder = window.firstResponder
      let selection = text.selectedRange()
      for (i, expected) in [3, 96, 3].enumerated() {
        if i > 0 { hits.move(i == 1 ? 1 : -1) }
        guard let hit = hits.selected, Timeline.reveal(hit, query: "repeatedHit", in: reopened)
        else { throw Issue("Find lost a repeated code result") }
        try await Task.sleep(for: .milliseconds(120))
        guard let host = second.visibleHost("a/code/reply/0"), let current = code(host),
          let layout = current.layoutManager, let container = current.textContainer,
          current.selectedRange() == selection, window.firstResponder === responder
        else { throw Issue("Local find changed the selection or first responder") }
        let line = (current.string as NSString).range(of: "sample\(expected) = repeatedHit")
        precondition(line.location != NSNotFound)
        let span = layout.glyphRange(forCharacterRange: line, actualCharacterRange: nil)
        let box = layout.boundingRect(forGlyphRange: span, in: container)
          .offsetBy(dx: current.textContainerOrigin.x, dy: current.textContainerOrigin.y)
        precondition(current.visibleRect.intersects(box), "Find failed to reach line \(expected)")
      }
      let at = second.y
      precondition(!Timeline.reveal(hits.selected!, query: "another-needle", in: reopened))
      precondition(second.y == at, "Stale find hit moved the scroll view")
      print("PASS forward and backward find in one tall code block, focus and stale hit")
      do {
        let finder = ChatFinder(reopened, model: restarted)
        defer { finder.stop() }
        restarted.chat = reopened
        finder.query = "repeatedHit"
        finder.move(1)
        for _ in 0..<200 where finder.searching { try await Task.sleep(for: .milliseconds(10)) }
        guard finder.status == "1/3" else { throw Issue("Local search lost the first hit") }
        // Insert immediately before pressing Previous, without yielding
        // the main actor to the coalesced rescan.
        reopened.lines.insert(Line(id: "earlier/reply", kind: .agent, text: "repeatedHit"), at: 0)
        finder.changed()
        finder.move(-1)
        for _ in 0..<200 where finder.searching { try await Task.sleep(for: .milliseconds(10)) }
        guard finder.status == "1/4", finder.matches.selected?.id == "earlier/reply",
          second.visibleIDs.contains("a/earlier/reply/0") else { throw Issue("Previous skipped prepended page") }
        reopened.lines.removeFirst()
        print("PASS local find steps from original row during a prepend")
      }
    #endif
    precondition(second.returnToLatest() && second.reading == nil)
    guard restarted.save(), ReadingStore(model.storage).position(key) == nil else {
      throw Issue("Return to latest retained a stale bookmark")
    }
    print("PASS bookmark after restart, delayed history, draft, repeated hits in long code, search and return to latest")
    #if SCROLL_TEST
      // Keep both IDs. Change only which message contains the literal.
      guard let stale = reopened.lines.firstIndex(where: { $0.id == "t40/reply" }),
        let correct = reopened.lines.firstIndex(where: { $0.id == "t11/reply" })
      else { throw Issue("Missing search revision fixture") }
      second.afterSearchScan = {
        var fresh = reopened.lines
        fresh[stale].text = "已修正"
        fresh[correct].text = "现在命中 #40!"
        reopened.lines = fresh
      }
      Timeline.find("#40!", in: reopened)
      try await Task.sleep(for: .milliseconds(300))
      guard second.afterSearchScan == nil, second.visibleIDs.contains("a/t11/reply/0"),
        !second.visibleIDs.contains("a/t40/reply/0")
      else { throw Issue("Revised search jumped to stale content") }
      precondition(second.returnToLatest() && second.reading == nil)
      print("PASS same-ID search snapshot replaced before reveal")

      // Context spans a frozen paragraph. A per-piece search would pick
      // the first occurrence, several viewports above the requested hit.
      let block = String(repeating: "中文🙂 " + String(repeating: "x", count: 96) + "\n", count: 16)
      let repeated = "crossPiece 早先的示例\n" + block + "\n" + block
        + "需要这里\n\ncrossPiece 最后结果\n" + block
      var scanner = ReplySlices()
      let pieces = scanner.render(repeated)
      precondition(pieces.count == 3 && pieces[2].hasPrefix("crossPiece"))
      reopened.lines.insert(Line(id: "pieces/reply", kind: .agent, text: repeated), at: 0)
      Timeline.find("crossPiece", in: reopened, snippet: "需要这里 crossPiece 最后结果")
      try await Task.sleep(for: .milliseconds(300))
      guard second.visibleIDs.contains("a/pieces/reply/2"),
        !second.visibleIDs.contains("a/pieces/reply/0")
      else { throw Issue("Search lost context at a Markdown boundary") }
      precondition(second.returnToLatest() && second.reading == nil)
      print("PASS search excerpt crosses Markdown pieces")

      // One tall piece creates a separate text view per paragraph. An
      // earlier literal must not mask the excerpt, even across an LF.
      @MainActor func runs(_ view: NSView) -> [SelectionView] {
        if let text = view as? SelectionView { return [text] }
        return view.subviews.filter { !$0.isHidden }.flatMap { runs($0) }
      }
      for (name, target) in [("line", "目标 sameRun 标记"), ("across", "目标\nsameRun 标记")] {
        let body = "较早 sameRun 示例\n" + String(repeating: "没有命中\n", count: 65)
          + target + "\n" + String(repeating: "后续内容\n", count: 16)
        var sliced = ReplySlices()
        precondition(sliced.render(body).count == 1)
        let item = "runs/" + name
        reopened.lines.insert(Line(id: item, kind: .agent, text: body), at: 0)
        Timeline.find("sameRun", in: reopened, snippet: "目标 sameRun 标记")
        try await Task.sleep(for: .milliseconds(300))
        guard let host = second.visibleHost("a/" + item + "/0") else { throw Issue("Missing paragraph") }
        let views = runs(host)
        // Verify the actual paragraph position in the clip view. On a
        // non-clipping NSTextView, visibleRect can extend outside bounds.
        func visible(_ view: SelectionView) -> Bool {
          let clip = second.contentView
          return clip.bounds.intersects(view.convert(view.bounds, to: clip))
        }
        guard let matching = views.first(where: { $0.string.contains("sameRun 标记") }), visible(matching),
          let earlier = views.first(where: { $0.string.contains("较早 sameRun") }), !visible(earlier)
        else { throw Issue("Earlier literal masked the matching paragraph") }
        earlier.setSelectedRange((earlier.string as NSString).range(of: "sameRun"))
        precondition(Timeline.findSelection(earlier, in: reopened) == nil)
        earlier.setSelectedRange(NSRange(location: 0, length: 0))
        let copies = views.filter { $0.string == "后续内容" }
        guard let i = copies.indices.dropFirst().first(where: { visible(copies[$0]) }) else {
          throw Issue("Missing repeated plain paragraph")
        }
        copies[i].setSelectedRange(NSRange(location: 0, length: "后续内容".utf16.count))
        let expected = (body as NSString).range(of: "后续内容").location + i * "后续内容\n".utf16.count
        precondition(Timeline.findSelection(copies[i], in: reopened)?.offset == expected)
        precondition(second.returnToLatest() && second.reading == nil)
        reopened.lines.removeAll { $0.id == item }
      }
      print("PASS same-piece duplicate literal and cross-line excerpt")

      let styled = "一、**命中**\n一、命中"
      let styledID = "runs/styled"
      reopened.lines.insert(Line(id: styledID, kind: .agent, text: styled), at: 0)
      Timeline.find("命中", in: reopened, snippet: "一、**命中**")
      try await Task.sleep(for: .milliseconds(300))
      guard let styledHost = second.visibleHost("a/" + styledID + "/0")
      else { throw Issue("Missing styled paragraphs") }
      let duplicates = runs(styledHost).filter { $0.string == "一、命中" }
      guard duplicates.count == 2 else { throw Issue("Expected two matching paragraphs") }
      for (i, view) in duplicates.enumerated() {
        view.setSelectedRange((view.string as NSString).range(of: "命中"))
        let expected = (styled as NSString).range(of: "命中", options: i == 0 ? [] : .backwards)
        precondition(Timeline.findSelection(view, in: reopened)?.offset == expected.location)
      }
      precondition(second.returnToLatest() && second.reading == nil)
      reopened.lines.removeAll { $0.id == styledID }
      print("PASS Find selection maps identical styled and literal paragraphs to their own offsets")

      // The full-text result includes the closing marker. The code
      // text view omits both fences and the language header.
      let fenceLines = (0..<120).map { i in
        "let line\(i) = " + (i == 3 || i == 119 ? "fenceHit" : "0")
      }.joined(separator: "\r\n")
      let rawFence = "  ````swift\r\n" + fenceLines + "\r\n  `````\r\n"
      // Above the general 128 KiB lookup budget, the known opening and
      // closing fence can still establish the exact source offset.
      let pad = String(repeating: "// " + String(repeating: "字", count: 370) + "\r\n", count: 120)
      let largeFence = "示例：\r\n" + rawFence.replacingOccurrences(of: fenceLines, with: pad + fenceLines)
      precondition(largeFence.utf8.count > 131_072)
      reopened.lines.insert(Line(id: "fence/reply", kind: .agent, text: largeFence), at: 0)
      Timeline.find("fenceHit", in: reopened, snippet: "let line119 = fenceHit `````")
      await second.waitForSeek()
      try await Task.sleep(for: .milliseconds(300))
      guard let fenceHost = second.visibleHost("a/fence/reply/0"), let fenceText = code(fenceHost),
        let layout = fenceText.layoutManager, let box = fenceText.textContainer
      else { throw Issue("Missing matched fenced reply") }
      let match = (fenceText.string as NSString).range(of: "line119")
      guard match.location != NSNotFound else { throw Issue("Missing final line") }
      let glyphRange = layout.glyphRange(forCharacterRange: match, actualCharacterRange: nil)
      let lastRect = layout.boundingRect(forGlyphRange: glyphRange, in: box)
        .offsetBy(dx: fenceText.textContainerOrigin.x, dy: fenceText.textContainerOrigin.y)
      precondition(fenceText.visibleRect.intersects(lastRect), "Lost search context at the closing marker")
      fenceText.setSelectedRange((fenceText.string as NSString).range(of: "fenceHit", options: .backwards))
      let expected = (largeFence as NSString).range(of: "fenceHit", options: .backwards)
      precondition(Timeline.findSelection(fenceText, in: reopened)?.offset == expected.location)
      precondition(second.returnToLatest() && second.reading == nil)
      print("PASS large fenced CRLF code, closing marker excerpt and exact selected occurrence")

      // The same excerpt in a middle piece needs two translations,
      // from full reply to slice and then from slice to code body.
      let splitPreamble = String(repeating: "中文🙂 " + String(repeating: "x", count: 90) + "\r\n", count: 6) + "\r\n"
      let splitSource = splitPreamble + splitPreamble
        + rawFence.replacingOccurrences(of: "fenceHit", with: "splitFenceHit") + "后记"
      var splitScanner = ReplySlices()
      precondition(splitScanner.render(splitSource).count == 4)
      reopened.lines.insert(Line(id: "split-fence/reply", kind: .agent, text: splitSource), at: 0)
      Timeline.find("splitFenceHit", in: reopened, snippet: "let line119 = splitFenceHit `````")
      try await Task.sleep(for: .milliseconds(300))
      guard let splitHost = second.visibleHost("a/split-fence/reply/2"), let splitView = code(splitHost),
        let splitManager = splitView.layoutManager, let splitBox = splitView.textContainer
      else { throw Issue("Missing middle Markdown piece") }
      let splitRange = (splitView.string as NSString).range(of: "line119")
      guard splitRange.location != NSNotFound else { throw Issue("Missing final split line") }
      let splitGlyph = splitManager.glyphRange(forCharacterRange: splitRange, actualCharacterRange: nil)
      let splitRect = splitManager.boundingRect(forGlyphRange: splitGlyph, in: splitBox)
        .offsetBy(dx: splitView.textContainerOrigin.x, dy: splitView.textContainerOrigin.y)
      precondition(splitView.visibleRect.intersects(splitRect), "Wrong occurrence in split Markdown code")
      precondition(second.returnToLatest() && second.reading == nil)
      reopened.lines.removeAll { $0.id == "split-fence/reply" }
      print("PASS repeated code literal in a middle piece and return to latest")

      second.contentView.scroll(to: .zero)
      second.reflectScrolledClipView(second.contentView)
      guard let top = second.reading else { throw Issue("Missing top reading position") }
      for y: CGFloat in [-16, -80, -32, 0] {
        second.contentView.setBoundsOrigin(NSPoint(x: 0, y: y))
        second.reflectScrolledClipView(second.contentView)
        guard let current = second.reading, current.id == top.id, current.offset == top.offset,
          let stored = restarted.readingStore.position(key), stored.row == top.id, stored.offset == top.offset
        else { throw Issue("Rubber-banding changed the top reading position") }
      }
      precondition(second.returnToLatest() && second.reading == nil)
      print("PASS preview and top bookmarks across elastic scrolling")

      // A new scroll schedules paging after this main-actor turn. Clear the
      // synthetic cursor before yielding even if the assertion would fail.
      reopened.earlier = "scroll-fixture"
      second.contentView.scroll(to: NSPoint(x: 0, y: 160))
      second.reflectScrolledClipView(second.contentView)
      let requested = second.hasQueuedOlder
      let returned = second.returnToLatest()
      let leaked = second.hasQueuedOlder
      reopened.earlier = ""
      guard requested, returned, !leaked, second.reading == nil else {
        throw Issue("Automatic history request survived return to latest")
      }
      print("PASS immediate return cancels queued edge request")
    #endif
  }

  #if SCROLL_TEST
    // Keep an actual glyph in view, not just the ID and pixel offset of
    // its containing row. The heading and the paragraph share one host.
    @MainActor static func checkReflow(_ root: URL) async throws {
      let chat = Chat(.codex, Session(id: "reflow", title: "fixture", cwd: root.path), root.path)
      chat.ready = true
      chat.opened = true
      chat.historyReady = true
      let workspace = root.appendingPathComponent("reflow.plist")
      let store = ReadingStore(workspace)
      store.clear()
      chat.readingStore = store
      let body = (0..<450).map { "测试\($0)🙂 plus " }.joined()
      chat.lines = [Line(id: "t/a", kind: .agent, text: "### 标题\n" + body)]
      var feed = FeedScroll(chat, saved: nil)
      let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: 600),
        styleMask: .borderless, backing: .buffered, defer: false)
      window.contentView = feed
      window.alphaValue = 0
      prepareWindow(window)
      let preferences = ReadingPreferences.shared
      let original = preferences.style
      defer { window.orderOut(nil); chat.close(); preferences.set(original) }
      let control = ReturnControl()
      feed.update(Timeline(chat: chat, pending: nil, arriving: nil, phase: .idle,
        jump: 0, footer: 88, follow: .constant(true), returnControl: control)) { _ in }
      func draw() {
        feed.layoutSubtreeIfNeeded()
        feed.displayIfNeeded()
        feed.verifyOffsets()
      }
      func paragraph(_ view: NSView) -> SelectionView? {
        if let text = view as? SelectionView, text.string == body { return text }
        for child in view.subviews { if let run = paragraph(child) { return run } }
        return nil
      }
      let id = "a/t/a/0"
      func line(at index: Int) throws -> (first: Int, y: CGFloat) {
        guard let host = feed.visibleHost(id), let text = paragraph(host), let layout = text.layoutManager
        else { throw Issue("Missing reflow paragraph") }
        let glyph = layout.glyphIndexForCharacter(at: index)
        var range = NSRange()
        let rect = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &range)
        let frame = text.convert(rect.offsetBy(dx: 0, dy: text.textContainerOrigin.y), to: feed.contentView)
        return (layout.characterIndexForGlyph(at: range.location), frame.minY)
      }
      draw()
      var drift: CGFloat = 0
      for token in ["测试210", "测试130"] {
        let start = try line(at: (body as NSString).range(of: token).location)
        feed.contentView.scroll(to: NSPoint(x: 0, y: start.y + 4))
        feed.reflectScrolledClipView(feed.contentView)
        draw()
        func check() throws {
          draw()
          drift = max(drift, abs(try line(at: start.first).y - feed.y + 4))
          guard drift < 1, let mark = feed.reading, mark.id == id,
            store.position("Codex/reflow")?.offset == mark.offset
          else { throw Issue("Reading line moved by \(drift) pt or bookmark lost after reflow") }
        }
        for width: CGFloat in [520, 470, 420, 455, 510, 640, 760] {
          window.setContentSize(NSSize(width: width, height: 600))
          try check()
        }
        feed.isHidden = true
        var enlarged = original
        enlarged.bodySize = 21
        enlarged.density = .relaxed
        preferences.set(enlarged)
        await withCheckedContinuation { resume in DispatchQueue.main.async { resume.resume() } }
        feed.isHidden = false
        feed.resumeDisplay()
        try check()
        let column = min(enlarged.column, feed.contentView.bounds.width - 48)
        guard feed.visibleHost(id)?.frame.width == column else { throw Issue("Hidden style change was lost") }
        preferences.set(original)
        await withCheckedContinuation { resume in DispatchQueue.main.async { resume.resume() } }
        try check()
      }
      // Drop the actual feed before the delayed save. The next mount
      // must work from Timeline's numeric position without a disk store.
      let start = try line(at: (body as NSString).range(of: "测试275").location)
      feed.contentView.scroll(to: NSPoint(x: 0, y: start.y + 4))
      feed.reflectScrolledClipView(feed.contentView)
      draw()
      feed.isHidden = true
      window.contentView = nil
      store.flush()
      let disk = ReadingStore(workspace)
      guard disk.position("Codex/reflow")?.line?.character == start.first else {
        throw Issue("Eviction lost the reading glyph before checkpoint")
      }
      func remount(_ owner: Chat, width: CGFloat) async throws {
        window.setContentSize(NSSize(width: width, height: 600))
        let host = NSHostingView(rootView: Timeline(chat: owner, pending: nil, arriving: nil, phase: .idle,
          jump: 0, footer: 88, follow: .constant(true), returnControl: control))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        guard let next = control.scroll, next !== feed, next.chat === owner else {
          throw Issue("Reading fixture failed to rebuild the feed")
        }
        feed = next
        draw()
        drift = max(drift, abs(try line(at: start.first).y - feed.y + 4))
        guard drift < 1, feed.reading?.id == id else { throw Issue("Restored glyph moved by \(drift) pt") }
      }
      chat.readingStore = nil
      try await remount(chat, width: 475)
      window.contentView = nil

      // A fresh chat ID cannot consult the previous tab's in-memory mark.
      let reopened = Chat(.codex, Session(id: "reflow", title: "fixture", cwd: root.path), root.path)
      defer { reopened.close() }
      reopened.ready = true
      reopened.opened = true
      reopened.historyReady = true
      reopened.readingStore = disk
      reopened.lines = chat.lines
      var enlarged = original
      enlarged.bodySize = 21
      enlarged.density = .relaxed
      preferences.set(enlarged)
      try await remount(reopened, width: 540)
      disk.flush()
      guard ReadingStore(workspace).position("Codex/reflow")?.line?.character == start.first else {
        throw Issue("Saving after reflow shifted the original glyph")
      }
      guard feed.returnToLatest() else { throw Issue("Failed to return after reflow") }
      window.setContentSize(NSSize(width: 420, height: 600))
      draw()
      disk.flush()
      guard feed.reading == nil, abs(feed.y - feed.maximum) < 1,
        ReadingStore(workspace).position("Codex/reflow") == nil
      else { throw Issue("Reflow overrode explicit return") }
      print("PASS long paragraph, reflow, eviction, restart, changed typography and return, drift pt", drift)
    }

    // A bookmark can be several pages away while the visible preview is
    // still pinned. Test the shelf's real key routing without a live RPC.
    @MainActor static func checkPendingReturn(_ root: URL) async throws {
      let model = Model()
      model.storage = root.appendingPathComponent("pending-return.plist")
      let chat = Chat(.codex, Session(id: "pending", title: "pending", cwd: root.path), root.path)
      chat.opened = true
      chat.draft = "保留草稿"
      model.register(chat)
      model.chat = chat
      let key = "Codex/pending"
      model.readingStore.set(.init(row: "a/t0/reply/0", offset: 5), for: key)
      model.readingStore.flush()
      let frame = NSRect(x: 0, y: 0, width: 800, height: 600)
      let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
      let shelf = ConversationShelf.Shelf(frame: frame)
      window.alphaValue = 0
      window.contentView = shelf
      prepareWindow(window)
      defer { window.orderOut(nil) }
      shelf.select(ConversationShelf(model: model, selected: chat, collapsed: false))
      @MainActor func feed(_ view: NSView) -> FeedScroll? {
        if let result = view as? FeedScroll { return result }
        for child in view.subviews { if let result = feed(child) { return result } }
        return nil
      }
      @MainActor func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<80 {
          shelf.layoutSubtreeIfNeeded()
          if condition() { return }
          try await Task.sleep(for: .milliseconds(25))
        }
        throw Issue("Timed out waiting for bookmark return control")
      }
      try await wait { feed(shelf)?.boundReturnControl != nil }
      guard let scroll = feed(shelf), let control = scroll.boundReturnControl else {
        throw Issue("Missing bookmark return control")
      }
      let latest = NSEvent.keyEvent(with: .keyDown, location: .zero,
        modifierFlags: [.option, .command, .function, .numericPad],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, characters: "\u{F701}", charactersIgnoringModifiers: "\u{F701}",
        isARepeat: false, keyCode: 125)!
      precondition(!control.restoring && !shelf.performKeyEquivalent(with: latest))
      chat.error = "加载失败"
      chat.lines = [Line(id: "latest/reply", kind: .agent, text: "最新消息")]
      try await wait { scroll.stamp == chat.revision }
      precondition(!control.restoring && !shelf.performKeyEquivalent(with: latest))
      chat.loadingOlder = true
      chat.earlier = "pending-page"
      chat.error = ""
      chat.ready = true
      chat.historyReady = true
      try await wait { control.restoring }
      chat.olderError = "翻页失败"
      try await wait { !control.restoring }
      precondition(!shelf.performKeyEquivalent(with: latest))
      chat.olderError = ""
      try await wait { control.restoring }

      // Selection can change a layout pass before the old page is hidden.
      model.chat = Chat(.codex, Session(id: "other", title: "other", cwd: root.path), root.path)
      model.readingStore.set(.init(row: "m/other/q", offset: 8), for: "Codex/other")
      precondition(!shelf.performKeyEquivalent(with: latest) && model.readingStore.position(key) != nil)
      model.chat = chat
      precondition(scroll.reading == nil && shelf.performKeyEquivalent(with: latest))
      precondition(model.save())
      let saved = ReadingStore(model.storage)
      precondition(saved.position(key) == nil && saved.position("Codex/other")?.offset == 8)
      chat.lines = (0..<100).map { Line(id: "t\($0)/reply", kind: .agent, text: "历史 \($0)") }
      chat.earlier = ""
      chat.loadingOlder = false
      try await wait { !control.restoring && scroll.stamp == chat.revision && scroll.maximum > 1000 }
      precondition(scroll.reading == nil && abs(scroll.y - scroll.maximum) < 1 && chat.draft == "保留草稿")
      precondition(!shelf.performKeyEquivalent(with: latest))
      print("PASS return shortcut cancels pending bookmark and skips blank, failed or inactive previews")

      let finder = ChatFinder(chat, model: model)
      defer { finder.stop() }
      // Send all keys before the first detached scan can report its hits.
      finder.query = "历史 2"
      for step in [1, 1, -1, 1] { finder.move(step) }
      try await wait { !finder.searching }
      precondition(finder.status == "2/11" && finder.matches.selected?.id == "t20/reply")
      finder.query = "历史 3"
      for step in [-1, -1] { finder.move(step) }
      try await wait { !finder.searching }
      precondition(finder.status == "10/11" && finder.matches.selected?.id == "t38/reply")
      finder.query = "历史 4"
      for step in [1, 1] { finder.move(step) }
      finder.query = "历史 5"
      finder.move(1)
      try await wait { !finder.searching }
      precondition(finder.status == "1/11" && finder.matches.selected?.id == "t5/reply")
      print("PASS rapid next and previous commands during a scan and replacement of the query")

      // Move during the initial debounce. Results should refresh without
      // scrolling away again. A subsequent explicit Next can still jump.
      finder.query = "历史 1"
      scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.maximum / 2))
      scroll.reflectScrolledClipView(scroll.contentView)
      guard let held = scroll.reading else { throw Issue("Missing mid-search reader") }
      try await wait { !finder.searching }
      precondition(finder.status == "1/11" && scroll.reading?.id == held.id)
      finder.move(1)
      precondition(finder.status == "2/11" && scroll.visibleIDs.contains("a/t10/reply/0"))

      @MainActor func page(_ term: String, duringLoad: @escaping @MainActor () -> Void) async throws {
        finder.query = term
        finder.move(1)
        try await wait { !finder.searching }
        precondition(finder.matches.selected == nil)
        finder.loadEarlier { owner in
          owner.loadingOlder = true
          defer { owner.loadingOlder = false }
          duringLoad()
          // A Next or Previous request can finish an empty scan first.
          for _ in 0..<80 where finder.searching { try? await Task.sleep(for: .milliseconds(10)) }
          guard !finder.searching else { return false }
          let rows = (0..<2).map { Line(id: "\(term)\($0)/reply", kind: .agent, text: term) }
          owner.lines.insert(contentsOf: rows, at: 0)
          finder.changed()
          return true
        }
        try await wait { !finder.searching && finder.matches.hits.count == 2 && scroll.stamp == chat.revision }
      }
      try await page("更早甲") { precondition(scroll.returnToLatest()) }
      precondition(scroll.reading == nil && model.save() && ReadingStore(model.storage).position(key) == nil)
      finder.move(1)
      precondition(finder.status == "2/2" && scroll.reading != nil)
      try await page("更早乙") {
        precondition(scroll.returnToLatest())
        finder.move(-1)
      }
      precondition(finder.status == "2/2" && scroll.reading != nil)
      try await page("更早丙") {
        finder.move(-1)
        precondition(scroll.returnToLatest())
      }
      precondition(scroll.reading == nil && model.readingStore.position(key) == nil)
      try await page("更早丁") {
        finder.move(-1)
        finder.move(-1)
      }
      precondition(finder.status == "1/2" && finder.matches.selected?.id == "更早丁0/reply")
      precondition(scroll.returnToLatest())
      print("PASS manual scroll and return during local find, followed by explicit next and previous")
    }

    @MainActor static func checkRenumberedHistory(_ root: URL) async throws {
      let setting = "Tandem.restoreReading"
      let previous = UserDefaults.standard.object(forKey: setting)
      defer { UserDefaults.standard.set(previous, forKey: setting) }
      UserDefaults.standard.set(true, forKey: setting)
      let frame = NSRect(x: 0, y: 0, width: 800, height: 720)
      let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
      window.alphaValue = 0
      defer { window.orderOut(nil) }
      let ids = (0..<120).map(String.init)
      let paragraphs = Array(repeating: "一行内容", count: 26).joined(separator: "\n\n")
      func history(_ names: [String], tall: Bool, block: String? = nil, blockID: String = "60") -> HistoryPage {
        let items: [JSON] = names.map { id in
          let high = tall && ["60", "61", "new-60", "new-61"].contains(id)
          let text = id == blockID ? block : nil
          return ["type": "agentMessage", "id": id, "text": text ?? (high ? paragraphs : "回复")]
        }
        return HistoryPage([["id": "t", "status": "completed", "items": items]])
      }
      @MainActor func install(_ chat: Chat, _ control: ReturnControl) async throws -> FeedScroll {
        let host = NSHostingView(rootView: Timeline(chat: chat, pending: nil, arriving: nil,
          phase: .idle, jump: 0, footer: 88, follow: .constant(true), returnControl: control)
          .frame(width: 800, height: 720))
        window.contentView = host
        prepareWindow(window)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        guard let feed = control.scroll, feed.window === window else { throw Issue("Missing feed") }
        return feed
      }
      // An accepted empty page can look like a spinner if a cursor is
      // concatenated with the old loading flag. No network or real Chat.
      do {
        let item = Session(id: "pager-test", title: "pager-test", cwd: root.path)
        let chat = Chat(.codex, item, root.path)
        chat.opened = true
        chat.ready = true
        chat.historyReady = true
        var first = history(ids, tall: false)
        first.next = "A"
        guard chat.accept(first) else { throw Issue("Missing synthetic history") }
        chat.loadingOlder = true
        let control = ReturnControl()
        let feed = try await install(chat, control)
        feed.resumeDisplay()
        precondition(feed.projectedPager?.loading == true)
        let passes = feed.fullOffsetPasses
        var empty = HistoryPage([])
        empty.next = "A*"
        chat.prepend(empty)
        chat.loadingOlder = false
        feed.resumeDisplay()
        precondition(feed.projectedPager?.loading == false && feed.fullOffsetPasses == passes)
        chat.olderError = "e\u{301}"
        feed.resumeDisplay()
        chat.olderError = "é"
        feed.resumeDisplay()
        precondition(feed.projectedPager?.error.utf8.elementsEqual("é".utf8) == true)
        chat.olderError = ""
        chat.activeTurn = "live"
        chat.running = true
        chat.lines.append(Line(id: "live/reply", kind: .agent, text: "开始"))
        feed.resumeDisplay()
        feed.contentView.scroll(to: NSPoint(x: 0, y: feed.maximum / 2))
        feed.reflectScrolledClipView(feed.contentView)
        guard let mark = feed.reading else { throw Issue("Missing reader during paging") }
        let originalPasses = feed.fullOffsetPasses
        for busy in [true, false] {
          chat.loadingOlder = busy
          chat.event("item/agentMessage/delta", ["threadId": chat.sessionID, "turnId": "live",
            "itemId": "reply", "delta": "🙂"], nil)
          chat.flushText()
          feed.resumeDisplay()
          precondition(feed.projectedPager?.loading == busy && feed.deferredThrough == chat.revision)
          precondition(feed.fullOffsetPasses == originalPasses && feed.reading?.id == mark.id)
        }
        precondition(feed.returnToLatest() && feed.renderedText(for: "live/reply") == "开始🙂🙂")
        chat.running = false
        chat.prepend(HistoryPage([]))
        feed.resumeDisplay()
        precondition(feed.projectedPager == nil)
        print("PASS empty page, loading indicator, retry tooltip and last page")
      }
      for count in [3, 5] {
        let middle = count / 2
        let cases = [(false, false, middle, false), (true, false, middle, false),
          (false, false, middle, true)] + (0..<count).map { (false, true, $0, false) }
        for (remove, tall, slot, clamped) in cases {
          let key = "renumber-\(count)-\(remove)-\(tall)-\(slot)-\(clamped)"
          let chat = Chat(.codex, Session(id: key, title: key, cwd: root.path), root.path)
          let workspace = root.appendingPathComponent(key + ".plist")
          let diskKey = "Codex/" + key
          let store = ReadingStore(workspace)
          chat.readingStore = store
          if tall || clamped { store.set(.init(row: "a/t/60/0", offset: 9), for: diskKey) }
          chat.opened = true
          chat.ready = true
          chat.historyReady = !clamped
          let initial = clamped ? Array(ids.prefix(64)) : ids
          guard chat.accept(history(initial, tall: tall)) else { throw Issue("Rejected synthetic turn") }
          let control = ReturnControl()
          var feed = try await install(chat, control)
          if !tall && !clamped {
            feed.contentView.scroll(to: NSPoint(x: 0, y: feed.maximum / 2))
            feed.reflectScrolledClipView(feed.contentView)
          }
          try await Task.sleep(for: .milliseconds(100))
          guard let mark = feed.reading, let actual = ids.firstIndex(where: { mark.id == "a/t/\($0)/0" }),
            actual > count, actual + count < ids.count else { throw Issue("No middle reply in \(key)") }
          if clamped {
            guard feed.maximum > 0, actual < 60, store.position(diskKey)?.row == "a/t/60/0"
            else { throw Issue("Expected a clamped disk preview in \(key)") }
          }
          let i = clamped ? 60 : actual
          let range = (i - slot)...(i - slot + count - 1)
          let survivor = "a/t/\(range.upperBound + 1)/0"
          let screen = (feed.visibleFrames[survivor]?.minY ?? .infinity) - feed.y
          if tall {
            guard i == 60, abs(mark.offset - 9) < 2, screen >= 720 - 88 else {
              throw Issue("Expected both edges outside the readable area in \(key)")
            }
          } else if !clamped && screen >= 720 - 88 {
            throw Issue("Missing readable successor in \(key)")
          }
          if count == 5 {
            // Exercise a further preview on remount before the canonical page.
            window.contentView = nil
            chat.historyReady = false
            chat.lines = Array(chat.lines.suffix(3))
            feed = try await install(chat, control)
            guard feed.maximum == 0 else { throw Issue("Expected short preview in \(key)") }
          }
          var names = ids
          if remove { names.removeSubrange(range) }
          else { for j in range { names[j] = "new-\(j)" } }
          chat.historyReady = true
          guard chat.accept(history(names, tall: tall)) else { throw Issue("Rejected replacement in \(key)") }
          try await Task.sleep(for: .milliseconds(120))
          guard let repaired = feed.reading else { throw Issue("Unexpected follow in \(key)") }
          if tall || clamped {
            guard repaired.id == "a/t/new-60/0", abs(repaired.offset - 9) < 2 else {
              throw Issue("Lost position inside renumbered replies in \(key)")
            }
          } else {
            guard let current = feed.visibleFrames[survivor], abs(current.minY - feed.y - screen) < 2
            else { throw Issue("Readable reply moved in \(key)") }
          }
          store.flush()
          guard let saved = ReadingStore(workspace).position(diskKey), saved.row == repaired.id,
            abs(saved.offset - repaired.offset) < 2 else { throw Issue("Stale bookmark in \(key)") }
          feed.verifyOffsets()
          guard feed.returnToLatest(), feed.reading == nil, store.position(diskKey) == nil
          else { throw Issue("Return failed in \(key)") }
        }
      }

      // There is no stable left edge at the very beginning of a chat.
      func opening(_ replaced: Int) -> HistoryPage {
        let items: [JSON] = (0..<120).map { i in
          let name = i < replaced ? "new-\(i)" : "\(i)"
          if i == 0 {
            return ["id": name, "type": "userMessage", "content": [["type": "text", "text": paragraphs]]]
          }
          return ["id": name, "type": "agentMessage", "text": i == 1 ? paragraphs : "回复 \(i)"]
        }
        return HistoryPage([["id": "t", "status": "completed", "items": items]])
      }
      for count in [3, 5] {
        for y: CGFloat in [0, 71] {
          let key = "opening-\(count)-\(Int(y))"
          let chat = Chat(.codex, Session(id: key, title: key, cwd: root.path), root.path)
          let store = ReadingStore(root.appendingPathComponent(key + ".plist"))
          chat.readingStore = store
          chat.opened = true
          chat.ready = true
          chat.historyReady = true
          guard chat.accept(opening(0)) else { throw Issue("Missing first turn") }
          let control = ReturnControl()
          var feed = try await install(chat, control)
          feed.contentView.scroll(to: NSPoint(x: 0, y: y))
          feed.reflectScrolledClipView(feed.contentView)
          try await Task.sleep(for: .milliseconds(80))
          guard let first = feed.reading, first.id == "m/t/0", abs(feed.y - y) < 2,
            feed.visibleFrames["a/t/\(count)/0"] == nil else {
            throw Issue("Expected the first stable reply offscreen in \(key)")
          }
          if count == 5 { window.contentView = nil }
          guard chat.accept(opening(count)) else { throw Issue("Rejected opening correction") }
          if count == 5 { feed = try await install(chat, control) }
          try await Task.sleep(for: .milliseconds(120))
          guard let next = feed.reading, next.id == "m/t/new-0",
            abs(next.offset - first.offset) < 2, abs(feed.y - y) < 2,
            store.position("Codex/" + key)?.row == next.id else {
            throw Issue("Lost first question in \(key)")
          }
          feed.verifyOffsets()
          store.flush()
          guard feed.returnToLatest(), feed.reading == nil else { throw Issue("Opening return failed") }
        }
      }

      // At the other edge, the reader can be well above the bottom even
      // inside the final reply. Keep it one slice, taller than the viewport.
      let endingText = String(repeating: "行\n\n", count: 65) + "末行"
      func ending(_ replaced: Int, size: Int, append: Bool) -> HistoryPage {
        var items: [JSON] = ((120 - size)..<120).map { i in
          let name = i >= 120 - replaced ? "new-\(i)" : "\(i)"
          return ["id": name, "type": "agentMessage", "text": i == 119 ? endingText : "回复 \(i)"]
        }
        if append { items.append(["id": "after", "type": "agentMessage", "text": "新消息"]) }
        return HistoryPage([["id": "t", "status": "completed", "items": items]])
      }
      for (size, count) in [(3, 1), (120, 1), (120, 3), (120, 5)] {
        let key = "ending-\(size)-\(count)"
        let chat = Chat(.codex, Session(id: key, title: key, cwd: root.path), root.path)
        let url = root.appendingPathComponent(key + ".plist")
        let store = ReadingStore(url)
        let diskKey = "Codex/" + key
        store.set(.init(row: "a/t/119/0", offset: 9), for: diskKey)
        chat.readingStore = store
        chat.opened = true
        chat.ready = true
        chat.historyReady = true
        guard chat.accept(ending(0, size: size, append: false)) else { throw Issue("Missing ending") }
        let control = ReturnControl()
        var feed = try await install(chat, control)
        guard let mark = feed.reading, mark.id == "a/t/119/0",
          abs(mark.offset - 9) < 2, feed.maximum - feed.y > 3 else {
          throw Issue("Expected a tall final reply in \(key)")
        }
        if count == 5 { window.contentView = nil }
        guard chat.accept(ending(count, size: size, append: count != 1)) else { throw Issue("Rejected ending") }
        if count == 5 { feed = try await install(chat, control) }
        try await Task.sleep(for: .milliseconds(120))
        store.flush()
        guard let repaired = feed.reading, repaired.id == "a/t/new-119/0",
          abs(repaired.offset - mark.offset) < 2,
          let position = ReadingStore(url).position(diskKey), position.row == repaired.id,
          abs(position.offset - repaired.offset) < 2 else { throw Issue("Lost ending in \(key)") }
        feed.verifyOffsets()
        guard feed.returnToLatest(), feed.reading == nil, store.position(diskKey) == nil
        else { throw Issue("Stale ending on return in \(key)") }
      }
      // A surviving source item is not proof that its final slice survived.
      let key = "shortened-markdown"
      let chat = Chat(.codex, Session(id: key, title: key, cwd: root.path), root.path)
      let store = ReadingStore(root.appendingPathComponent(key + ".plist"))
      let block = String(repeating: "中文👋 连续文字与代码测试\n\n", count: 46) + "结尾"
      var parser = ReplySlices()
      let last = parser.render(block).count - 1
      let anchor = "a/t/60/\(last)"
      store.set(.init(row: anchor, offset: 9), for: "Codex/" + key)
      chat.readingStore = store
      chat.opened = true
      chat.ready = true
      chat.historyReady = true
      guard last > 1, chat.accept(history(ids, tall: false, block: block)) else {
        throw Issue("Expected multiple Markdown slices")
      }
      let control = ReturnControl()
      let feed = try await install(chat, control)
      let successor = "a/t/61/0"
      guard feed.reading?.id == anchor, let before = feed.visibleFrames[successor] else {
        throw Issue("Missing neighboring reply after final Markdown slice")
      }
      let screenY = before.minY - feed.y
      guard screenY < 632, chat.accept(history(ids, tall: false)) else {
        throw Issue("Missing readable successor for shortened Markdown")
      }
      try await Task.sleep(for: .milliseconds(120))
      guard let after = feed.visibleFrames[successor], abs(after.minY - feed.y - screenY) < 2,
        let current = feed.reading, current.id != anchor,
        store.position("Codex/" + key)?.row == current.id else {
        throw Issue("Lost neighboring reply after Markdown correction")
      }
      feed.verifyOffsets()
      store.flush()
      // Short replies occupy projected rows without retaining scanners.
      // Renaming a large reply must retire its previous slices immediately.
      for version in 0..<3 {
        var corrected = ids
        corrected[60] = "large-\(version)"
        guard chat.accept(history(corrected, tall: false, block: block, blockID: corrected[60])) else {
          throw Issue("Rejected Markdown resync")
        }
        try await Task.sleep(for: .milliseconds(100))
        guard feed.stamp == chat.revision, feed.cachedSliceCount == 1 else {
          throw Issue("Retained outdated Markdown scanners after resync")
        }
      }
      guard chat.accept(history(ids, tall: false)) else { throw Issue("Rejected plain history") }
      try await Task.sleep(for: .milliseconds(100))
      guard feed.stamp == chat.revision, feed.cachedSliceCount == 0 else {
        throw Issue("Retained Markdown after replacement by plain history")
      }
      feed.verifyOffsets()
      print("PASS replaced Markdown scanners follow the current projection")

      let measuredIDs = feed.cachedHeightIDs
      let renumbered = ids.map { "replacement-" + $0 }
      guard !measuredIDs.isEmpty, chat.accept(history(renumbered, tall: false)) else {
        throw Issue("Missing measured history before renumber")
      }
      try await Task.sleep(for: .milliseconds(120))
      guard feed.stamp == chat.revision, !feed.cachedHeightIDs.isEmpty,
        feed.cachedHeightIDs.isDisjoint(with: measuredIDs) else {
        throw Issue("Kept measurements for rows outside the replacement history")
      }
      feed.verifyOffsets()
      print("PASS discarded obsolete row heights after full renumber")
      print("PASS renumber/delete 3/5, all tall slots, eviction, short and clamped previews, Markdown correction, corrected bookmark, return")
    }

    @MainActor static func checkReplacement(_ root: URL) async throws {
      let chat = Chat(.codex, Session(id: "replace", title: "fixture", cwd: root.path), root.path)
      chat.opened = true
      chat.ready = true
      chat.historyReady = true
      let lines = (0..<100).map { Line(id: "r\($0)/a", kind: .agent, text: "回复 \($0)") }
      chat.lines = lines
      let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
        styleMask: .borderless, backing: .buffered, defer: false)
      window.alphaValue = 0
      let container = FeedContainer(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
      window.contentView = container
      prepareWindow(window)
      defer { window.orderOut(nil) }
      let state = Timeline(chat: chat, pending: nil, arriving: nil, phase: .idle,
        jump: 0, footer: 88, follow: .constant(true))
      @MainActor func draw(_ feed: FeedScroll) {
        guard let container = feed.superview as? FeedContainer else { preconditionFailure("Detached feed") }
        container.needsLayout = true
        container.layoutSubtreeIfNeeded()
        feed.update(state) { _ in }
        container.layoutSubtreeIfNeeded()
        container.displayIfNeeded()
      }
      let feed = FeedScroll(chat, saved: nil)
      // First projection with a zero-size frame, then a real column.
      feed.update(state) { _ in }
      feed.verifyOffsets()
      precondition(feed.fullOffsetPasses == 1)
      container.install(feed)
      draw(feed)
      feed.verifyOffsets()
      precondition(feed.fullOffsetPasses == 1, "First width repeated an estimate-only pass")
      try await Task.sleep(for: .milliseconds(200))
      feed.contentView.scroll(to: NSPoint(x: 0, y: feed.maximum - 1400))
      feed.reflectScrolledClipView(feed.contentView)
      try await Task.sleep(for: .milliseconds(150))
      guard let mark = feed.reading, let i = lines.firstIndex(where: { "a/" + $0.id + "/0" == mark.id }),
        i + 1 < lines.count else { throw Issue("Missing replacement target") }
      let next = "a/" + lines[i + 1].id + "/0"
      guard let frame = feed.visibleFrames[next] else { throw Issue("Missing adjacent reply") }
      let screenY = frame.minY - feed.y
      chat.lines.remove(at: i)
      draw(feed)
      chat.lines.append(Line(id: "new/a", kind: .agent, text: "继续输出"))
      draw(feed)
      try await Task.sleep(for: .milliseconds(120))
      guard let same = feed.visibleFrames[next], feed.reading != nil,
        abs(same.minY - feed.y - screenY) < 2 else { throw Issue("Adjacent row moved after deletion") }
      feed.detach()

      // Reopen from memory without a ReadingStore. The first projection
      // deliberately omits the anchor and both of its neighbors.
      chat.ready = false
      chat.historyReady = false
      chat.lines = Array(lines.suffix(3))
      let replacement = FeedScroll(chat, saved: mark)
      let nextContainer = FeedContainer(frame: container.bounds)
      window.contentView = nextContainer
      nextContainer.install(replacement)
      draw(replacement)
      precondition(replacement.maximum == 0)
      chat.lines = lines
      chat.historyReady = true
      chat.ready = true
      draw(replacement)
      try await Task.sleep(for: .milliseconds(120))
      guard let restored = replacement.reading, restored.id == mark.id,
        abs(restored.offset - mark.offset) < 2 else { throw Issue("In-memory anchor lost to preview") }
      print("PASS deletion preserves adjacent reply, in-memory anchor survives short preview")
    }
  #endif

  @MainActor static func checkOverflow() async throws {
    let table =
      "| Column1 | Column2 | Column3 | Column4 | Column5 |\n| --- | --- | --- | --- | --- |\n| A | B | C | D | E |"
    let text =
      table + "\n\n- 示例\n```swift\nlet a = \"" + String(repeating: "abcdef", count: 12) + "\"\n```"
    let host = NSHostingView(rootView: RichReply(text: text, columnWidth: 380).frame(width: 380))
    let w = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 380, height: 445), styleMask: .borderless,
      backing: .buffered, defer: false)
    w.contentView = host
    w.alphaValue = 0
    prepareWindow(w)
    @MainActor func list(_ v: NSView) -> [NSScrollView] {
      if let f = v as? NSScrollView { return [f] }
      return v.subviews.flatMap { list($0) }
    }
    try await Task.sleep(for: .milliseconds(450))
    host.layoutSubtreeIfNeeded()
    let wide = list(host).filter { $0.documentView!.frame.width > $0.contentView.bounds.width }
    // A list item immediately before a fence must not move the code card.
    // Only its 14 pt inner padding on each side reduces the scroll width.
    guard wide.contains(where: { abs($0.frame.width - (host.bounds.width - 28)) < 1 }) else {
      throw Issue("Fenced code no longer spans the reading column")
    }
    print("overflow rails", wide.count)
    for item in wide {
      item.contentView.scroll(to: NSPoint(x: 40, y: 0))
      item.reflectScrolledClipView(item.contentView)
      print("wide offset", item.contentView.bounds.minX)
    }
    guard wide.count == 2 && wide.allSatisfy({ $0.contentView.bounds.minX > 0 }) else { exit(30) }
    w.setContentSize(NSSize(width: 840, height: 445))
    host.rootView = RichReply(text: text, columnWidth: 840).frame(width: 840)
    try await Task.sleep(for: .milliseconds(400))
    host.layoutSubtreeIfNeeded()
    print("fit rails", list(host).count)
    guard list(host).isEmpty else { exit(31) }

    // Reach the last column beyond the normal 8,000 pt prose container.
    let header = "|" + String(repeating: "列|", count: 90)
    let rule = "|" + String(repeating: "---|", count: 90)
    let data = "|首列START|" + String(repeating: "值|", count: 88) + "末列END|"
    let wideTable = [header, rule, data].joined(separator: "\n")
    host.rootView = RichReply(text: wideTable, columnWidth: 840)
      .frame(width: 840)
    try await Task.sleep(for: .milliseconds(150))
    host.layoutSubtreeIfNeeded()
    @MainActor func glyph(_ query: String, in node: NSView) -> (rect: NSRect, visible: NSRect)? {
      guard !node.isHidden else { return nil }
      if let view = node as? SelectionView, view.string.contains(query),
        let manager = view.layoutManager, let container = view.textContainer {
        let range = (view.string as NSString).range(of: query)
        let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let rect = manager.boundingRect(forGlyphRange: glyphs, in: container)
          .offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
        return (rect, view.visibleRect)
      }
      for child in node.subviews {
        if let found = glyph(query, in: child) { return found }
      }
      return nil
    }
    guard let rail = list(host).first, let doc = rail.documentView else { exit(32) }
    let x = doc.bounds.width - rail.contentView.bounds.width
    rail.contentView.scroll(to: NSPoint(x: x, y: 0))
    rail.reflectScrolledClipView(rail.contentView)
    try await Task.sleep(for: .milliseconds(60))
    host.displayIfNeeded()
    guard let (last, visible) = glyph("END", in: doc) else { exit(32) }
    print("90 columns, last glyphs", last, "visible", visible)
    guard last.minX > 8_000, last.width > 0, visible.contains(last) else { exit(33) }

    // Find must reveal both ends of each nested scroll view, even when
    // the whole reply already fits vertically.
    let chat = Chat(.codex, nil, CommandLine.arguments[1])
    chat.ready = true
    chat.historyReady = true
    let code = "let codeHead = \"" + String(repeating: "abcdef", count: 55) + "codeTail\""
    chat.lines = [Line(id: "wide/table", kind: .agent, text: wideTable),
      Line(id: "wide/code", kind: .agent, text: "```swift\n" + code + "\n```")]
    let timeline = NSHostingView(rootView: Timeline(chat: chat, pending: nil, arriving: nil,
      phase: .idle, jump: 0, footer: 0, follow: .constant(true)).frame(width: 840, height: 445))
    w.contentView = timeline
    try await Task.sleep(for: .milliseconds(250))
    timeline.layoutSubtreeIfNeeded()
    for query in ["END", "START", "codeTail", "codeHead"] {
      let hits = try TranscriptMatches.scan(query, count: chat.lines.count) { i in
        (chat.lines[i].id, chat.lines[i].text)
      }
      guard let hit = hits.selected, Timeline.reveal(hit, query: query, in: chat) else {
        throw Issue("Missing overflow match: \(query)")
      }
      try await Task.sleep(for: .milliseconds(60))
      timeline.layoutSubtreeIfNeeded()
      guard let (rect, area) = glyph(query, in: timeline), area.intersects(rect),
        area.minX <= rect.minX, rect.maxX <= area.maxX else {
        throw Issue("Find left \(query) outside the horizontal viewport")
      }
    }
    print("PASS find at both ends of a wide table and a long code line")
    w.orderOut(nil)
  }
}
