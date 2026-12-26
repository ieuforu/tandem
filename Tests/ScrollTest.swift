import SwiftUI

#if LIVE
  @testable import TandemCore
#endif

// A deterministic input trace, not a display FPS measurement. The layout
// timer covers the NSClipView move plus synchronous layout/display. The step
// timer also catches work queued between steps (including timer jitter).
@main struct ScrollTest {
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
  }

  @MainActor static func main() async throws {
    checkPrefetchBudget()
    let app = NSApplication.shared
    UserDefaults.standard.set(1, forKey: "Tandem.recents.visibility")
    app.setActivationPolicy(.prohibited)
    let root = URL(fileURLWithPath: CommandLine.arguments[1])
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

  @MainActor static func checkInteraction(_ root: URL) async throws {
    try await checkOverflow()
    try await checkReadingStore(root)
    try await checkReading(root)
  }

  @MainActor static func checkReadingStore(_ root: URL) async throws {
    let setting = "Tandem.restoreReading"
    let defaults = UserDefaults.standard
    let previous = defaults.object(forKey: setting)
    defer { defaults.set(previous, forKey: setting) }
    defaults.set(true, forKey: setting)
    let url = root.appendingPathComponent("bookmarks.plist")
    let store = ReadingStore(url)
    store.clear()
    store.set(.init(row: "a/t1/answer/0", offset: 87.5), for: "Codex/first")
    // No workspace save here. An idle application still needs to checkpoint.
    for _ in 0..<40 {
      if FileManager.default.fileExists(atPath: store.file.path) { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    let disk = ReadingStore(url)
    precondition(disk.position("Codex/first")?.offset == 87.5)
    precondition(disk.position("Codex/second") == nil)
    let attrs = try FileManager.default.attributesOfItem(atPath: disk.file.path)
    precondition((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    disk.set(.init(row: "phase", offset: 1), for: "Codex/invalid")
    disk.set(.init(row: "m/value", offset: .nan), for: "Codex/invalid")
    precondition(disk.position("Codex/invalid") == nil)
    let start = Date()
    for i in 0..<256 {
      disk.set(.init(row: "m/\(i)", offset: 1, touched: start.addingTimeInterval(Double(i + 1))),
        for: "Codex/\(i)")
    }
    disk.flush()
    let reloaded = ReadingStore(url)
    precondition(reloaded.position("Codex/first") == nil)
    for i in 0..<256 { precondition(reloaded.position("Codex/\(i)")?.row == "m/\(i)") }
    defaults.set(false, forKey: setting)
    precondition(reloaded.position("Codex/0") == nil)
    reloaded.clear()
    reloaded.set(.init(row: "m/disabled", offset: 1), for: "Codex/0")
    reloaded.flush()
    precondition(!FileManager.default.fileExists(atPath: reloaded.file.path))
    defaults.set(true, forKey: setting)
    try Data("corrupt".utf8).write(to: reloaded.file)
    let damaged = ReadingStore(url)
    precondition(damaged.position("Codex/0") == nil)
    damaged.clear()
    print("PASS reading store debounce, permissions, validation, eviction, disabled setting, corrupt data")
  }

  // Recreate the model, chat and native scroll view. Deliberately keep this
  // chat inactive on disk, so restore() cannot open a live server connection.
  @MainActor static func checkReading(_ root: URL) async throws {
    let setting = "Tandem.restoreReading"
    let previous = UserDefaults.standard.object(forKey: setting)
    defer { UserDefaults.standard.set(previous, forKey: setting) }
    UserDefaults.standard.set(true, forKey: setting)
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
      window.orderFront(nil)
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
    let restarted = Model()
    restarted.storage = model.storage
    restarted.restore()
    guard let reopened = restarted.tabs.first, reopened.id != chat.id,
      reopened.draft == chat.draft else { throw Issue("Missing restored draft") }
    reopened.opened = true
    reopened.lines = Array(chat.lines.suffix(5))
    let second = try await display(reopened)
    precondition(second.reading == nil)
    reopened.lines = chat.lines
    reopened.ready = true
    reopened.historyReady = true
    try await Task.sleep(for: .milliseconds(300))
    guard let after = second.reading, after.id == before.id,
      abs(after.offset - before.offset) < 2 else { throw Issue("Lost bookmark on delayed load") }
    Timeline.find("#25!", in: reopened)
    try await Task.sleep(for: .milliseconds(200))
    precondition(second.visibleIDs.contains("a/t25/reply/0"))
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
    #endif
    precondition(second.returnToLatest() && second.reading == nil)
    guard restarted.save(), ReadingStore(model.storage).position(key) == nil else {
      throw Issue("Return to latest retained a stale bookmark")
    }
    print("PASS bookmark after restart, delayed history, draft, repeated hits in long code, search and return to latest")
  }

  @MainActor static func checkOverflow() async throws {
    let table =
      "| Column1 | Column2 | Column3 | Column4 | Column5 |\n| --- | --- | --- | --- | --- |\n| A | B | C | D | E |"
    let text =
      table + "\n\n```swift\nlet a = \"" + String(repeating: "abcdef", count: 12) + "\"\n```"
    let host = NSHostingView(rootView: RichReply(text: text, columnWidth: 380).frame(width: 380))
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
    host.rootView = RichReply(text: text, columnWidth: 840).frame(width: 840)
    try await Task.sleep(for: .milliseconds(400))
    host.layoutSubtreeIfNeeded()
    print("fit rails", list(host).count)
    guard list(host).isEmpty else { exit(31) }

    // Reach the last column beyond the normal 8,000 pt prose container.
    let header = "|" + String(repeating: "列|", count: 90)
    let rule = "|" + String(repeating: "---|", count: 90)
    let data = "|" + String(repeating: "值|", count: 89) + "末列END|"
    host.rootView = RichReply(text: [header, rule, data].joined(separator: "\n"), columnWidth: 840)
      .frame(width: 840)
    try await Task.sleep(for: .milliseconds(150))
    host.layoutSubtreeIfNeeded()
    @MainActor func tableView(_ node: NSView) -> SelectionView? {
      if let v = node as? SelectionView, v.string.contains("END") { return v }
      for child in node.subviews {
        if let found = tableView(child) { return found }
      }
      return nil
    }
    guard let rail = list(host).first, let doc = rail.documentView, let view = tableView(doc),
      let manager = view.layoutManager, let container = view.textContainer else { exit(32) }
    let x = doc.bounds.width - rail.contentView.bounds.width
    rail.contentView.scroll(to: NSPoint(x: x, y: 0))
    rail.reflectScrolledClipView(rail.contentView)
    try await Task.sleep(for: .milliseconds(60))
    host.displayIfNeeded()
    let end = (view.string as NSString).range(of: "END")
    let glyphs = manager.glyphRange(forCharacterRange: end, actualCharacterRange: nil)
    let last = manager.boundingRect(forGlyphRange: glyphs, in: container)
      .offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
    print("90 columns, last glyphs", last, "visible", view.visibleRect)
    guard last.minX > 8_000, last.width > 0, view.visibleRect.contains(last) else { exit(33) }
    w.orderOut(nil)
  }
}
