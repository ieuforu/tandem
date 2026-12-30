import SwiftUI

// Time synchronous model and layout work, not compositor frames. Keep fixture
// construction, correctness checks and run-loop waits outside each sample.
@main @MainActor struct HistoryStress {
  static func report(_ name: String, _ samples: [Double]) {
    let times = samples.sorted()
    let stats = [0.5, 0.95, 0.99, 1.0].map {
      String(format: "%.3f", times[Int(ceil($0 * Double(times.count))) - 1])
    }
    print(name, "n", times.count, "ms p50/p95/p99/max", stats.joined(separator: "/"),
      "over 120Hz/60Hz budgets", times.filter { $0 > 1000.0 / 120 }.count,
      times.filter { $0 > 1000.0 / 60 }.count)
  }

  static func memory(_ name: String) throws {
    let sample = SamplingSnapshot.capture()
    guard let memory = sample.footprint, let peak = sample.peakRSS else { throw Issue("No process metrics") }
    print(name, String(format: "footprint %.2f MiB, peak RSS %.2f MiB", memory, peak))
  }

  static func page(_ turns: Range<Int>) -> HistoryPage {
    var page = HistoryPage([])
    page.next = "before-\(turns.lowerBound)"
    page.turnIDs.reserveCapacity(turns.count)
    page.lines.reserveCapacity(turns.count * 2)
    for i in turns {
      let id = "t\(i)"
      let reply = i.isMultiple(of: 12)
        ? "**进度** \(i)\n\n| 项目 | 数值 |\n| --- | ---: |\n| 记录 | \(i) |\n\n```swift\nlet n = \(i)\n```"
        : "已完成第 \(i) 轮。检查滚动位置与文本追加。"
      page.turnIDs.append(id)
      page.lines.append(Line(id: "\(id)/q", kind: .user, text: "检查 \(i)"))
      page.lines.append(Line(id: "\(id)/a", kind: .agent, text: reply))
    }
    return page
  }

  static func main() async throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let root = CommandLine.arguments[1]
    let mode = CommandLine.arguments.dropFirst(2).first ?? "--baseline"
    if mode == "--blocks" {
      try RenderLab.run()
      return
    }
    if mode != "--genui" {
      try await replay(root, paged: false, lab: mode != "--baseline")
      try await replay(root, paged: true)
    }
    if mode == "--lab" || mode == "--genui" {
      try await GenUILab.run(root)
    }
    precondition(!app.windows.contains(where: \.isVisible))
  }

  static func replay(_ root: String, paged: Bool, lab: Bool = false) async throws {
    let app = NSApplication.shared
    let id = paged ? "paged-fixture" : "fixture"
    let chat = Chat(.codex, Session(id: id, title: id, cwd: root), root)
    chat.ready = !paged // Supply pages directly and disable automatic RPC prefetch.
    chat.historyReady = true
    let host = FeedContainer(frame: CGRect(x: 0, y: 0, width: 860, height: 680))
    let feed = FeedScroll(chat, saved: nil)
    host.install(feed)
    // NSScrollView only delivers tracking to FeedScroll with a window.
    // Leave this backing hierarchy unordered throughout, even at startup.
    let backing = NSWindow(contentRect: host.bounds, styleMask: .borderless, backing: .buffered, defer: true)
    backing.contentView = host
    defer {
      precondition(!app.windows.contains(where: \.isVisible) && !backing.isKeyWindow && !chat.rpc.connected)
      backing.contentView = nil
      chat.close()
    }
    let control = ReturnControl()
    func render() {
      feed.update(Timeline(chat: chat, pending: nil, arriving: nil, phase: .working,
        jump: 0, footer: 70, follow: .constant(true), returnControl: control)) { _ in }
      host.layoutSubtreeIfNeeded()
    }
    func scroll(to y: CGFloat) {
      feed.contentView.scroll(to: NSPoint(x: 0, y: y))
      feed.reflectScrolledClipView(feed.contentView)
      host.layoutSubtreeIfNeeded()
    }
    func completed(_ turns: Range<Int>) -> HistoryPage {
      var result = page(turns)
      result.status = "completed"
      for id in result.turnIDs { result.results[id] = TurnResult(status: "completed") }
      return result
    }
    if paged {
      precondition(chat.accept(completed(0..<8)) && chat.lines.count == 16)
    } else {
      print("Offscreen 100,000-message replay. Synchronous CPU-side timings only, not measured FPS.")
      try memory("empty")
      // Deliberately stress the resident projection independently of the
      // normal first page of eight turns. This is not a cold-open benchmark.
      precondition(chat.accept(page(0..<50_000)) && chat.lines.count == 100_000)
    }
    chat.running = true
    chat.activeTurn = "live"
    var expected = "开始"
    func append(_ chunk: String) {
      chat.event("item/agentMessage/delta", ["threadId": chat.sessionID, "turnId": "live",
        "itemId": "reply", "delta": chunk], nil)
      chat.flushText()
      render()
    }
    append(expected)
    try await Task.sleep(for: .milliseconds(200))
    feed.verifyOffsets()
    if paged {
      let recentCursor = chat.earlier
      var drift: CGFloat = 0
      func anchored(_ change: () -> Void) async throws {
        guard let mark = feed.reading, let original = feed.visibleFrames[mark.id]
        else { throw Issue("Paged reader missing before mutation") }
        let y = original.minY - feed.y
        func check() throws {
          guard let current = feed.reading, current.id == mark.id, let frame = feed.visibleFrames[mark.id]
          else { throw Issue("Paged reader replaced at \(mark.id)") }
          drift = max(drift, abs(current.offset - mark.offset), abs(frame.minY - feed.y - y))
          guard drift <= 0.5 else { throw Issue("Paged reader moved \(drift)pt at \(mark.id)") }
        }
        change()
        render()
        try check()
        let chunk = " \(chat.revision)"
        expected += chunk
        append(chunk)
        try await Task.sleep(for: .milliseconds(12))
        try check()
        feed.verifyOffsets()
        precondition(chat.lines.last?.text == expected && chat.historyWindow.fits(chat.lines))
      }
      // Move the reader onto each newly loaded page before asking for another.
      // The live turn stays pinned behind the gap as older pages rotate out.
      for i in 1...24 {
        scroll(to: min(240, feed.maximum * 0.2))
        try await Task.sleep(for: .milliseconds(24))
        let lower = -16 * i
        try await anchored {
          chat.prepend(completed(lower..<(lower + 16)))
          chat.trimHistory(older: true)
        }
        precondition(chat.historyWindow.gapPages == max(0, i - 10))
        precondition(chat.lines.count == 17 + min(i, 10) * 32 && chat.earlier == "before-\(lower)")
      }
      precondition(chat.historyWindow.gap == "t0/q" && chat.historyWindow.recentCursor == recentCursor)
      // Approach the real gap row from above without crossing into the pinned tail.
      for _ in 0..<100 {
        if feed.visibleIDs.contains("history-gap") || feed.y >= feed.maximum { break }
        scroll(to: min(feed.maximum, feed.y + 340))
      }
      guard feed.visibleIDs.contains("history-gap") else { throw Issue("Missing history-gap row") }
      for i in stride(from: 14, through: 9, by: -1) {
        scroll(to: feed.maximum * 0.8)
        try await Task.sleep(for: .milliseconds(24))
        let lower = -16 * i
        let cursor = "before-\(lower + 16)"
        precondition(chat.historyCursor == cursor)
        try await anchored {
          precondition(chat.restoreHistoryPage(completed(lower..<(lower + 16)), cursor: cursor, trimming: true))
        }
        precondition(chat.historyWindow.gapPages == i - 1 && chat.lines.count == 337)
        precondition(chat.earlier == "before-\(lower - 9 * 16)")
      }
      precondition(feed.returnToLatest())
      try await Task.sleep(for: .milliseconds(200))
      render()
      precondition(chat.historyWindow.gap == nil && chat.earlier == recentCursor && chat.lines.count == 17)
      precondition(chat.lines.first?.id == "t0/q" && !feed.visibleIDs.contains("history-gap"))
      append(" 完成")
      precondition(feed.reading == nil && abs(feed.maximum - feed.y) <= 0.5)
      precondition(feed.renderedText(for: "live/reply") == expected + " 完成")
      feed.verifyOffsets()
      print("PASS 8-turn initial page, 24 prepends, 6 restores, live tail and cursor, max drift pt", drift)
      return
    }
    try memory("resident")
    precondition(feed.maximum > 1_000_000)
    // A fast return from scroll(to:) cannot count as a landing if it
    // leaves blank hosts or text from a previously recycled row onscreen.
    func containsText(_ view: NSView, _ text: String) -> Bool {
      guard !view.isHidden, view.alphaValue > 0 else { return false }
      if let run = view as? NSTextView, run.string == text { return !run.bounds.isEmpty }
      if let label = view as? NSTextField, label.stringValue == text { return !label.bounds.isEmpty }
      return view.subviews.contains { containsText($0, text) }
    }
    func landing(at position: CGFloat) throws -> (id: String, y: CGFloat) {
      let bounds = feed.contentView.bounds
      guard feed.reading != nil, abs(feed.y - feed.maximum * position) < bounds.height else {
        throw Issue("Jump missed the requested viewport at \(position)")
      }
      var witness: (id: String, y: CGFloat)?
      let frames = feed.visibleFrames
      let ordered = frames.values.sorted { $0.minY < $1.minY }
      for (a, b) in zip(ordered, ordered.dropFirst()) {
        guard b.minY >= a.maxY, b.minY - a.maxY <= 22 else { throw Issue("Gap or overlap at \(position)") }
      }
      for (id, frame) in frames where bounds.contains(frame) {
        let parts = id.split(separator: "/")
        if id.hasPrefix("m/t"), parts.count == 3, let turn = Int(parts[1].dropFirst()) {
          guard let host = feed.visibleHost(id), containsText(host, "检查 \(turn)") else {
            throw Issue("Missing or stale question at \(id)")
          }
          continue
        }
        guard id.hasPrefix("a/t"), parts.count == 4, let turn = Int(parts[1].dropFirst()),
          !turn.isMultiple(of: 12) else { continue }
        guard let row = feed.visibleHost(id), row.window === backing,
          containsText(row, "已完成第 \(turn) 轮。检查滚动位置与文本追加。")
        else { throw Issue("Missing or stale reply at \(id)") }
        let y = frame.minY - feed.y
        if witness == nil || abs(y - bounds.height / 2) < abs(witness!.y - bounds.height / 2) {
          witness = (id, y)
        }
      }
      guard let witness else { throw Issue("Jump at \(position) displayed no complete plain reply") }
      return witness
    }
    func checkSettled(_ witness: (id: String, y: CGFloat)) throws {
      guard let row = feed.visibleHost(witness.id), abs(row.frame.minY - feed.y - witness.y) <= 0.5 else {
        throw Issue("Jump drifted after settling at \(witness.id)")
      }
    }
    var moves = [Double](), jumps = [Double](), peakHosts = 0
    for position: CGFloat in [0.85, 0.5, 0.15] {
      let jump = ScrollProbe.now()
      scroll(to: feed.maximum * position)
      jumps.append(ScrollProbe.ms(jump))
      let landed = try landing(at: position)
      try await Task.sleep(for: .milliseconds(180))
      try checkSettled(landed)
      let initial = feed.y
      for i in 0..<80 {
        let start = ScrollProbe.now()
        scroll(to: feed.y + (i < 60 ? 64 : -64))
        moves.append(ScrollProbe.ms(start))
        peakHosts = max(peakHosts, feed.documentView!.subviews.count)
        precondition(!feed.visibleIDs.isEmpty && feed.reading != nil)
        try await Task.sleep(for: .milliseconds(8))
      }
      precondition(feed.y - initial > 1_000 && peakHosts < 128)
      try await Task.sleep(for: .milliseconds(180))
      feed.verifyOffsets()
    }
    report("jump", jumps)
    report("scroll", moves)
    print("peak attached views", peakHosts)
    try memory("after scrolling")
    guard let mark = feed.reading, let rect = feed.visibleFrames[mark.id] else { throw Issue("Missing reader") }
    let pinnedY = rect.minY - feed.y
    var drift: CGFloat = 0
    func checkReader() throws {
      guard let current = feed.reading, current.id == mark.id, let frame = feed.visibleFrames[mark.id]
      else { throw Issue("Reading anchor replaced") }
      drift = max(drift, abs(current.offset - mark.offset), abs(frame.minY - feed.y - pinnedY))
      guard drift <= 0.5 else { throw Issue("Reader moved \(drift)pt") }
    }
    var streamed = [Double](), prepends = [Double]()
    for i in 1...64 {
      let lower = -16 * i
      let older = page(lower..<(lower + 16))
      let start = ScrollProbe.now()
      chat.prepend(older)
      render()
      prepends.append(ScrollProbe.ms(start))
      try checkReader()
      precondition(chat.earlier == older.next && chat.lines.first?.id == older.lines.first?.id)
      for j in 0..<4 {
        let chunk = " \(i).\(j)🙂"
        expected += chunk
        let t = ScrollProbe.now()
        append(chunk)
        streamed.append(ScrollProbe.ms(t))
        try checkReader()
      }
      try await Task.sleep(for: .milliseconds(8))
      try checkReader()
      if i.isMultiple(of: 16) { try memory("page \(i) lines \(chat.lines.count)") }
    }
    report("prepend 16 turns", prepends)
    report("stream while reading", streamed)
    feed.verifyOffsets()
    precondition(feed.deferredThrough != nil && chat.lines.last?.text == expected)
    let jump = ScrollProbe.now()
    precondition(feed.returnToLatest())
    host.layoutSubtreeIfNeeded()
    print("return to latest ms", ScrollProbe.ms(jump))
    try await Task.sleep(for: .milliseconds(200))
    precondition(feed.reading == nil && abs(feed.maximum - feed.y) <= 0.5)
    precondition(feed.deferredThrough == nil && feed.renderedText(for: "live/reply") == expected)
    feed.verifyOffsets()
    var following = [Double]()
    for i in 0..<48 {
      let chunk = " 答复 \(i)"
      expected += chunk
      let start = ScrollProbe.now()
      append(chunk)
      following.append(ScrollProbe.ms(start))
      try await Task.sleep(for: .milliseconds(8))
      precondition(feed.reading == nil && abs(feed.maximum - feed.y) <= 0.5)
    }
    precondition(feed.renderedText(for: "live/reply") == expected)
    report("stream while following", following)
    try memory("return")
    print("PASS 100k history, 64 prepends, 256 deferred and 48 followed deltas, max reader drift pt", drift)

    // Keep the original three cold jumps separately comparable. Reverse
    // immediately, before queued cleanup and prefetch can run, then stream
    // while reading and verify that the final location survives idle work.
    var reversals = [Double]()
    for i in 0..<6 {
      let low = 0.08 + CGFloat(i) * 0.045
      for position in [low, 1 - low] {
        let start = ScrollProbe.now()
        // Fractional clip origins expose cumulative rounding during prefetch.
        scroll(to: floor(feed.maximum * position) + 0.25)
        reversals.append(ScrollProbe.ms(start))
        let landed = try landing(at: position)
        if position == low { continue }
        let delta = " 反向跳转 \(i)"
        expected += delta
        append(delta)
        try checkSettled(landed)
        try await Task.sleep(for: .milliseconds(180))
        try checkSettled(landed)
        _ = try landing(at: position)
        precondition(feed.documentView!.subviews.count < 128)
      }
    }
    report("jump with reversals", reversals)
    if lab {
      // Start on the first line of a real prose row. The rest of that
      // paragraph wraps and unwraps, but the first line must stay put.
      let row = try landing(at: feed.y / feed.maximum)
      scroll(to: feed.y + row.y + 4)
      try await Task.sleep(for: .milliseconds(180))
      try await resize(backing, feed: feed, anchor: row.id) { delta in
        expected += delta
        append(delta)
      }
    }
    precondition(feed.returnToLatest())
    host.layoutSubtreeIfNeeded()
    append(" 回到底部")
    try await Task.sleep(for: .milliseconds(180))
    precondition(feed.reading == nil && abs(feed.maximum - feed.y) <= 0.5)
    precondition(feed.deferredThrough == nil && feed.renderedText(for: "live/reply") == expected + " 回到底部")
    feed.verifyOffsets()
    print("PASS synchronous jump content, reversal, idle position, streamed updates and follow")
  }

  static func resize(_ window: NSWindow, feed: FeedScroll, anchor: String,
    append: (String) -> Void) async throws {
    guard let host = window.contentView, let first = feed.visibleFrames[anchor] else {
      throw Issue("Missing resize anchor \(anchor)")
    }
    let original = host.bounds.size
    let initialY = first.minY - feed.y
    let initialPasses = feed.fullOffsetPasses
    var timings = [Double]()
    var drift: CGFloat = 0
    var tallest = first.height
    var firstReflow: Double?
    func check(_ size: NSSize) throws {
      guard feed.reading?.id == anchor, let row = feed.visibleHost(anchor) else {
        throw Issue("Lost resize anchor \(anchor)")
      }
      drift = max(drift, abs(row.frame.minY - feed.y - initialY))
      tallest = max(tallest, row.frame.height)
      let column = min(ReadingPreferences.shared.style.column, floor(feed.contentView.bounds.width - 48))
      guard drift <= 0.5, row.frame.width == column,
        host.bounds.size == size, feed.frame.size == size else {
        throw Issue("Stale layout or \(drift)pt drift while resizing to \(host.bounds.size)")
      }
    }
    feed.viewWillStartLiveResize()
    do {
      defer { feed.viewDidEndLiveResize() }
      for i in 1...48 {
        let step = CGFloat(min(i, 48 - i))
        let size = NSSize(width: original.width - step * 23, height: original.height - step * 6)
        let start = ScrollProbe.now()
        window.setContentSize(size)
        host.layoutSubtreeIfNeeded()
        let elapsed = ScrollProbe.ms(start)
        timings.append(elapsed)
        if firstReflow == nil, feed.visibleFrames[anchor]?.width != first.width { firstReflow = elapsed }
        if i.isMultiple(of: 4) { append(" 缩放 \(i)") }
        try check(size)
        try await Task.sleep(for: .milliseconds(8))
        try check(size)
      }
    }
    try await Task.sleep(for: .milliseconds(180))
    try check(original)
    guard let firstReflow, tallest > first.height,
      feed.visibleFrames[anchor]?.height == first.height else { throw Issue("Resize failed to reflow and restore text") }
    feed.verifyOffsets()
    report("live resize (synchronous layout only, not FPS)", timings)
    print("first width reflow (synchronous layout) ms", firstReflow)
    let passes = feed.fullOffsetPasses - initialPasses
    guard passes == 0 else { throw Issue("Live resize rebuilt all offsets \(passes) times") }
    print("PASS live resize with streaming, full offset passes", passes, "max drift pt", drift)
  }
}
