import SwiftUI

// Measures synchronous event ingestion through FeedScroll.update, not display FPS.
@main struct StreamTest {
  @MainActor static func main() async throws {
    let app = NSApplication.shared
    UserDefaults.standard.set(1, forKey: "Tandem.recents.visibility")
    app.setActivationPolicy(.prohibited)
    let root = URL(fileURLWithPath: CommandLine.arguments[1])
    let chat = Chat(.codex, Session(id: "demo", title: "demo", cwd: root.path), root.path)
    chat.ready = true
    chat.opened = true
    let m = Model()
    m.storage = root.appendingPathComponent("test.plist")
    m.chat = chat
    m.tabs = [chat]
    m.selected = .codex
    func add(_ kind: Line.Kind, _ text: String, _ id: String) {
      chat.lines.append(Line(id: id, kind: kind, text: text))
    }
    for i in 0..<1000 {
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
    chat.running = true
    add(.agent, "开始", "t/live")
    let host = NSHostingView(rootView: Desk(model: m).frame(width: 1110, height: 720))
    let w = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1110, height: 720), styleMask: .borderless,
      backing: .buffered, defer: false)
    w.contentView = host
    w.alphaValue = 0
    w.orderFront(nil)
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
    let timeline = Timeline(chat: chat, pending: nil, arriving: nil, phase: .working,
      jump: 0, footer: f.footer, follow: .constant(true))
    func append(_ text: String, id: String = "live") {
      chat.event("item/agentMessage/delta", ["threadId": "demo", "turnId": "t",
        "itemId": id, "delta": text], nil)
      chat.flushText()
    }
    func update() {
      f.update(timeline) { _ in }
      precondition((f.deferredThrough ?? f.stamp) == chat.revision && !f.visibleIDs.isEmpty)
    }
    update()
    let initial = f.incrementalUpdates
    var expected = "开始"
    for pinned in [true, false] {
      if !pinned {
        f.contentView.scroll(to: NSPoint(x: 0, y: f.maximum - 2400))
        f.reflectScrolledClipView(f.contentView)
        try await Task.sleep(for: .milliseconds(250))
      }
      let shown = f.renderedText(for: "t/live")
      let passes = f.layoutPasses
      let mark = f.reading
      if !pinned { precondition(mark != nil) }
      var times = [Double]()
      for i in 0..<120 {
        let part = i % 10 == 0 ? "\n\n**进度**\n\n" : "继续测试文字 "
        expected += part
        let start = now()
        append(part)
        update()
        times.append(now() - start)
        if i % 10 == 0 { await Task.yield() }
        precondition(chat.lines.last?.text == expected)
        if let mark, !pinned {
          precondition(f.reading?.id == mark.id && abs((f.reading?.offset ?? 0) - mark.offset) < 1)
        }
      }
      report(pinned ? "tail" : "reading", times)
      if !pinned {
        precondition(f.deferredThrough == chat.revision && f.incrementalUpdates - initial == 120)
        precondition(f.renderedText(for: "t/live") == shown)
        print("reading layout passes including speculative work", f.layoutPasses - passes)
        let index = f.incrementalUpdates
        f.contentView.scroll(to: NSPoint(x: 0, y: f.maximum))
        f.reflectScrolledClipView(f.contentView)
        precondition(f.incrementalUpdates == index + 1 && f.deferredThrough == nil)
        precondition(f.reading == nil && abs(f.maximum - f.y) < 1)
      }

    }
    precondition(f.incrementalUpdates - initial == 121)
    print("PASS 120 visible patches, 120 deferred updates, one catch-up")
    precondition(f.renderedText(for: "t/live") == expected)
    let count = f.incrementalUpdates
    append("A")
    append("B")
    update()
    precondition(f.incrementalUpdates == count + 1 && chat.lines.last?.text == expected + "AB")
    chat.lines.insert(Line(id: "earlier1", kind: .user, text: "前页"), at: 0)
    append("C")
    update()
    precondition(f.incrementalUpdates == count + 1)
    append("修正")
    chat.upsert(Line(id: "t/live", kind: .agent, text: "服务端覆盖"))
    append("。")
    update()
    precondition(f.incrementalUpdates == count + 1 && chat.lines.last?.text == "服务端覆盖。")
    precondition(f.renderedText(for: "t/live") == "服务端覆盖。")
    chat.lines.append(Line(id: "t/tool", kind: .tool, text: "tool"))
    append("追加")
    update()
    precondition(f.incrementalUpdates == count + 1 && f.renderedText(for: "t/live") == "服务端覆盖。追加")
    // A new publication during an active layout must never replace the
    // data currently being measured. It joins the next transaction.
    let merges = f.mergesDuringCommit
    let callback = f.onMetrics
    var inside = false
    f.onMetrics = { _, _, _ in
      precondition(!inside)
      inside = true
      f.onMetrics = callback
      chat.upsert(Line(id: "t/next", kind: .agent, text: "nested"))
      f.update(timeline) { _ in }
      precondition(f.stamp != chat.revision)
      inside = false
    }
    chat.upsert(Line(id: "t/before", kind: .agent, text: "trigger"))
    update()
    precondition(f.mergesDuringCommit > merges && f.renderedText(for: "t/next") == "nested")
    precondition(!StreamViewport.shouldDefer(distanceBelow: 120, following: false, deferred: true))
    precondition(StreamViewport.shouldDefer(distanceBelow: 120, following: false, deferred: false))
    precondition(!StreamViewport.shouldDefer(distanceBelow: 999, following: true, deferred: true))
    // Offscreen deltas followed by a correction must converge even without scrolling back.
    f.contentView.scroll(to: NSPoint(x: 0, y: f.maximum - 2300))
    f.reflectScrolledClipView(f.contentView)
    append(" change", id: "next")
    update()
    precondition(f.deferredThrough != nil)
    chat.upsert(Line(id: "t/next", kind: .agent, text: "corrected"))
    update()
    precondition(f.deferredThrough == nil && f.renderedText(for: "t/next") == "corrected")
    print("PASS nested transactions and correction during freeze")
    var blocks = ReplySlices()
    let code = "正文\n\n" + String(repeating: "中文🙂\n\n", count: 65) + "```swift\n"
    _ = blocks.render(code)
    let more = code + String(repeating: "let a = 1\n\n", count: 80)
    blocks.appendVerified(more)
    precondition(blocks.pieces.joined() == more && blocks.pieces.last!.contains("```swift"))
    blocks.appendVerified(more + "```\n\n收尾")
    precondition(blocks.pieces.joined() == more + "```\n\n收尾")
    print("PASS 3001 lines, 240 flushes, coalescing, invalidation, Markdown")
  }
}
