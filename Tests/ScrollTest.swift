import SwiftUI

#if LIVE
  @testable import TandemCore
#endif

// A deterministic input trace, not a display FPS measurement. The layout
// timer covers the NSClipView move plus synchronous layout/display. The step
// timer also catches work queued between steps (including timer jitter).
@main struct ScrollTest {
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
    for i in 0..<100 {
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
    if CommandLine.arguments.contains("--short") {
      for i in 0..<100 {
        add(.agent, "接下来看看修改的效果，确认图片和表格的位置是否正确。第 \(i) 次", "progress\(i)")
        add(.tool, "abc", "toolB\(i)")
      }
    }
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
    var failures = 0
    var allLayout = [Double]()
    let short = CommandLine.arguments.contains("--short")
    print(short ? "short progress and tools" : "Markdown, tables and code")
    print(
      "ready", f.y, f.maximum, f.documentView!.subviews.count, w.screen?.maximumFramesPerSecond ?? 0
    )
    func run(_ name: String, _ n: Int, _ delta: CGFloat, _ wait: Double) async throws {
      var costs = [Double]()
      var late = [Double]()
      var total = [Double]()
      var missed = 0
      var checked = 0
      var drift = 0
      for i in 0..<n {
        let prev = f.documentView!.subviews.filter { $0.frame.intersects(f.contentView.bounds) }.map
        { ($0, $0.frame.minY - f.y) }
        let start = now()
        let dy = delta * (i % 3 == 2 ? 3 : 1)
        let next = max(0, min(f.maximum, f.y + dy))
        f.contentView.scroll(to: NSPoint(x: 0, y: next))
        f.reflectScrolledClipView(f.contentView)
        let moved = now()
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let finish = now()
        if f.visibleIDs.isEmpty { missed += 1 }
        // Compare the position of a row which stayed visible. Measuring a
        // new row may change the document offset but must not move this row.
        if let a = prev.first(where: {
          $0.0.superview != nil && $0.0.frame.intersects(f.contentView.bounds)
        }), next > 2, f.y < f.maximum - 2 {
          checked += 1
          if abs(a.0.frame.minY - f.y - a.1 + dy) > 1.5 { drift += 1 }
        }
        costs.append(moved - start)
        total.append(finish - start)
        try await Task.sleep(for: .milliseconds(max(0.1, wait - (now() - start))))
        late.append(now() - start)
      }
      if missed != 0 || drift != 0 || checked < n / 2 || f.documentView!.subviews.count > 110 {
        failures += 1
      }
      print(
        "==", name, n, "checked", checked, "gap", missed, "drift", drift, "hosts",
        f.documentView!.subviews.count)
      report("move", costs)
      allLayout += total
      report("layout", total)
      report("cadence", late)
    }
    try await run("up", 180, -32, 8.33)
    try await run("return", 180, 32, 8.33)
    try await run("fling", 60, -115, 16.67)
    try await run("return2", 60, 115, 16.67)
    report("combined", allLayout)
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
    w.orderOut(nil)
    if !short { try await checkOverflow() }
    if failures > 0 { exit(28) }
    print("PASS scroll coverage, stable rows, direction changes, stream while reading")
  }

  @MainActor static func checkOverflow() async throws {
    let table =
      "| Column1 | Column2 | Column3 | Column4 | Column5 |\n| --- | --- | --- | --- | --- |\n| A | B | C | D | E |"
    let text =
      table + "\n\n```swift\nlet a = \"" + String(repeating: "abcdef", count: 12) + "\"\n```"
    let host = NSHostingView(rootView: RichReply(text: text).frame(width: 380))
    let w = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 380, height: 445), styleMask: .borderless,
      backing: .buffered, defer: false)
    w.contentView = host
    w.alphaValue = 0
    w.orderFront(nil)
    @MainActor func list(_ v: NSView) -> [NSScrollView] {
      if let f = v as? NSScrollView { return [f] }
      return v.subviews.flatMap { list($0) }
    }
    try await Task.sleep(for: .milliseconds(450))
    host.layoutSubtreeIfNeeded()
    let wide = list(host).filter { $0.documentView!.frame.width > $0.contentView.bounds.width }
    print("overflow rails", wide.count)
    for item in wide {
      item.contentView.scroll(to: NSPoint(x: 40, y: 0))
      item.reflectScrolledClipView(item.contentView)
      print("wide offset", item.contentView.bounds.minX)
    }
    guard wide.count == 2 && wide.allSatisfy({ $0.contentView.bounds.minX > 0 }) else { exit(30) }
    w.setContentSize(NSSize(width: 840, height: 445))
    host.rootView = RichReply(text: text).frame(width: 840)
    try await Task.sleep(for: .milliseconds(400))
    host.layoutSubtreeIfNeeded()
    print("fit rails", list(host).count)
    guard list(host).isEmpty else { exit(31) }
    w.orderOut(nil)
  }
}
