import SwiftUI

// Measures synchronous event ingestion through FeedScroll.update, not display FPS.
@main struct StreamTest {
  private static let functional = ProcessInfo.processInfo.environment["TANDEM_CI_SUITE"] == "functional"

  static func checkDeferral() {
    var deferred = false
    func step(_ distance: Double, following: Bool = false, expect: Bool) {
      deferred = StreamViewport.shouldDefer(
        distanceBelow: distance, following: following, deferred: deferred)
      precondition(deferred == expect, "unexpected deferral at \(distance) pt")
    }
    for _ in 0..<3 {
      for _ in 0..<10 { step(120, expect: false) }
      step(160, expect: false)
      step(161, expect: true)
      for _ in 0..<10 { step(120, expect: true) }
      step(81, expect: true)
      step(80, expect: false)
      step(0, expect: false)
    }
    step(999, expect: true)
    step(999, following: true, expect: false)
    step(999, following: true, expect: false)
    step(120, expect: false)
    print("PASS stable deferral across stationary batches, threshold crossings and bottom follow")
  }

  @MainActor static func checkStreamLine() {
    let prefix = "稳定文字🙂"
    let bounds = NSRect(x: 0, y: 0, width: 340, height: 400)
    let host = NSHostingView(rootView: RichReply(text: prefix, streaming: true, columnWidth: bounds.width))
    host.sizingOptions = []
    host.frame = bounds
    func selectedText(_ view: NSView) -> SelectionView? {
      if let text = view as? SelectionView { return text }
      for child in view.subviews {
        if let text = selectedText(child) { return text }
      }
      return nil
    }
    func show(_ text: String, live: Bool) -> SelectionView? {
      host.rootView = RichReply(text: text, streaming: live, columnWidth: bounds.width)
      host.layoutSubtreeIfNeeded()
      return selectedText(host)
    }
    let short = prefix + String(repeating: "第3个PNG文件，**粗体**和`Swift`👩‍💻。", count: 3)
    guard let native = show(short, live: true) else { preconditionFailure("missing live text") }
    let rendered = prefix + String(repeating: "第3个PNG文件，粗体和Swift👩‍💻。", count: 3)
    precondition(native.string == rendered && native.isSelectable)
    let range = NSRange(location: 2, length: 2)
    native.setSelectedRange(range)
    let manager = native.layoutManager!, container = native.textContainer!
    func fragments() -> [NSRect] {
      manager.ensureLayout(for: container)
      var lines = [NSRect]()
      manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) {
        _, used, _, _, _ in lines.append(used)
      }
      return lines
    }
    let before = fragments(), size = native.bounds.size
    precondition(before.count > 1 && size.width > 0)
    precondition(show(short, live: false) === native && fragments() == before && native.bounds.size == size)
    precondition(native.selectedRange() == range)
    let start = String(repeating: "文", count: 341)
    precondition(start.utf8.count == 1023 && show(start, live: true) === native)
    native.setSelectedRange(range)
    for live in [true, false] {
      let text = start + "字继续"
      precondition(show(text, live: live) === native && native.string == text)
      precondition(native.selectedRange() == range && native.bounds.width == size.width)
      let font = native.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
      precondition(font?.pointSize == ReadingPreferences.shared.style.size)
    }
    // Drive intermediate animation positions in an unattached host so these
    // checks do not depend on display availability, timing or the frame rate.
    let begin = prefix.utf16.count
    func line(_ text: String, _ visible: Int, live: Bool = true) -> some View {
      StreamLine(run: SelectableRun(value: ReplyTypography.prose(text), appending: live),
        animatableData: Double(visible))
    }
    let inkHost = NSHostingView(rootView: line(prefix, begin))
    inkHost.frame = bounds
    inkHost.layoutSubtreeIfNeeded()
    let view = selectedText(inkHost)!, layout = view.layoutManager!
    func color(_ offset: Int) -> NSColor? {
      layout.temporaryAttribute(.foregroundColor, atCharacterIndex: offset, effectiveRange: nil) as? NSColor
    }
    let linked = prefix + "👩‍💻[链接](https://example.org)结束"
    inkHost.rootView = line(linked, begin + 1)
    inkHost.layoutSubtreeIfNeeded()
    let link = (view.string as NSString).range(of: "链接")
    precondition(view.textStorage!.attribute(.link, at: link.location, effectiveRange: nil) != nil)
    if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      precondition(color(begin - 1) == nil && color(begin) == color(begin + 4) && color(begin)!.alphaComponent < 1)
      precondition(color(link.location) == nil && color(NSMaxRange(link)) != nil)
      let initial = color(begin)!.alphaComponent
      let size = view.bounds.size
      inkHost.rootView = line(linked, begin + 2)
      inkHost.layoutSubtreeIfNeeded()
      let advanced = color(begin)!.alphaComponent
      precondition(advanced > initial && view.bounds.size == size)
      // Retargeting the same burst cannot darken the edge again.
      inkHost.rootView = line(linked, begin + 1)
      inkHost.layoutSubtreeIfNeeded()
      precondition(color(begin)!.alphaComponent == advanced && view.bounds.size == size)
    }
    let ink = NSRange(location: begin, length: view.string.utf16.count - begin)
    view.setSelectedRange(ink)
    inkHost.rootView = line(linked, begin + 2, live: false)
    inkHost.layoutSubtreeIfNeeded()
    precondition(color(begin) == nil && view.quotedText(in: view.selectedRange()) == "👩‍💻链接结束")
    view.setSelectedRange(NSRange(location: 0, length: 0))
    inkHost.rootView = line(linked + String(repeating: "字", count: 128), begin + 4)
    inkHost.layoutSubtreeIfNeeded()
    precondition(color(view.string.utf16.count - 49) == nil)
    inkHost.rootView = line(prefix + "修订", begin)
    inkHost.layoutSubtreeIfNeeded()
    precondition(view.string == prefix + "修订" && color(begin) == nil)
    // The 48-unit limit lands inside this joined emoji. Skip it whole,
    // then settle the tail when the same host becomes history.
    let startOfBurst = view.string.utf16.count
    let burst = view.string + "👩‍💻" + String(repeating: "字", count: 46)
    inkHost.rootView = line(burst, startOfBurst)
    inkHost.layoutSubtreeIfNeeded()
    precondition(color(startOfBurst) == nil && color(startOfBurst + 4) == nil)
    if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      precondition(color(startOfBurst + 5) != nil)
    }
    inkHost.rootView = line(burst, startOfBurst, live: false)
    inkHost.layoutSubtreeIfNeeded()
    precondition(color(startOfBurst + 5) == nil)
    print("PASS identical live/static fragments, selection through cutoff, grapheme-safe ink and links")
  }

  @MainActor static func checkWaitingDots() async {
    // Use an injected occlusion state so that the test also runs with the display asleep.
    final class Window: NSWindow {
      var visibleForTest = false
      override var occlusionState: NSWindow.OcclusionState { visibleForTest ? .visible : [] }
    }
    struct Fixture: View {
      var state: ReplyState = .working
      var scheme: ColorScheme = .light
      var body: some View { ReplyBadge(state: state).environment(\.colorScheme, scheme) }
    }
    func dots(in view: NSView) -> WaitingDots.PulseView? {
      if let pulse = view as? WaitingDots.PulseView { return pulse }
      return view.subviews.lazy.compactMap { dots(in: $0) }.first
    }

    let window = Window(contentRect: NSRect(x: 0, y: 0, width: 220, height: 48),
      styleMask: .borderless, backing: .buffered, defer: false)
    let host = NSHostingView(rootView: Fixture())
    host.sizingOptions = []
    window.contentView = host
    window.alphaValue = 0
    window.orderFront(nil)
    defer { window.orderOut(nil) }
    host.layoutSubtreeIfNeeded()
    guard let view = dots(in: host), let layers = view.layer?.sublayers, layers.count == 3,
      let light = layers[0].backgroundColor else { preconditionFailure("missing waiting dots") }
    precondition(view.bounds.size == CGSize(width: 21, height: 5))
    for (index, dot) in layers.enumerated() {
      precondition(dot.bounds.size == CGSize(width: 5, height: 5) && dot.cornerRadius == 2.5)
      precondition(dot.position == CGPoint(x: 2.5 + 8 * CGFloat(index), y: 2.5))
    }

    func setVisible(_ visible: Bool) async {
      window.visibleForTest = visible
      NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
      await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        DispatchQueue.main.async { done.resume() }
      }
    }
    func checkStatic() {
      for dot in layers {
        precondition(dot.animationKeys()?.isEmpty ?? true)
        precondition(abs(dot.opacity - 0.7725) < 0.0001 && abs(dot.transform.m11 - 0.93) < 0.0001)
      }
    }
    checkStatic()
    host.rootView = Fixture(scheme: .dark)
    host.layoutSubtreeIfNeeded()
    guard let dark = layers[0].backgroundColor else { preconditionFailure("missing dark dot color") }
    precondition(dark != light && dots(in: host) === view)

    view.apply(color: dark, reduceMotion: false)
    await setVisible(true)
    if ProcessInfo.processInfo.isLowPowerModeEnabled {
      checkStatic()
    } else {
      for dot in layers {
        guard let pulse = dot.animation(forKey: "pulse") else { preconditionFailure("visible dot did not start") }
        precondition(abs(pulse.duration - 2 * .pi / 5.4) < 0.0001 && pulse.repeatCount.isInfinite)
      }
    }
    view.apply(color: dark, reduceMotion: true)
    checkStatic()
    view.apply(color: dark, reduceMotion: false)
    await setVisible(false)
    checkStatic()

    host.rootView = Fixture(state: .done)
    host.layoutSubtreeIfNeeded()
    precondition(dots(in: host) == nil && view.window == nil)
    print("PASS native waiting dots geometry, appearance, motion preference, occlusion and removal")
  }

  @MainActor static func checkPartialHandoff() async throws {
    // Even the short fixture must cross ParagraphBuffer.minimum.
    let text = "正在回复。" + (0..<(functional ? 384 : 1600)).map { "继续\($0)🙂 " }.joined()
    let prefix = String(text.dropLast(100))
    precondition(prefix.utf8.count >= ParagraphBuffer.minimum)
    func prepared() async throws -> ParagraphBuffer {
      let buffer = ParagraphBuffer(item: "t/live", width: 800)
      buffer.prepare(prefix)
      for _ in 0..<1000 {
        if buffer.preparedLength == prefix.utf16.count { return buffer }
        try await Task.sleep(for: .milliseconds(2))
      }
      preconditionFailure("timed out preparing prefix")
    }
    let cache = try await prepared()
    let value = ReplyTypography.plain(text)
    let coordinator = SelectableRun.Coordinator()
    guard let view = cache.take(value, coordinator: coordinator) else { preconditionFailure("missed prefix") }
    // The pending suffix must already be present before the SwiftUI update.
    precondition(view.string.utf8.elementsEqual(text.utf8) && coordinator.source === value)
    let revised = try await prepared()
    let correction = ReplyTypography.plain("改" + text.dropFirst())
    precondition(revised.take(correction, coordinator: .init()) == nil)
    let restyled = try await prepared()
    let changed = NSMutableAttributedString(attributedString: value)
    changed.addAttribute(.foregroundColor, value: NSColor.red, range: NSRange(location: 2, length: 1))
    precondition(restyled.take(changed, coordinator: .init()) == nil)
    print("PASS partial paragraph handoff, prefix correction and changed style")
  }

  @MainActor static func checkParagraphLimit() async throws {
    let limit = 96 * 1024
    let prefix = String(repeating: "a", count: limit)
    let buffer = ParagraphBuffer(item: "t/live", width: 800)
    var text = prefix
    buffer.prepare(text)
    for _ in 0..<64 {
      text += String(repeating: "b", count: 1024)
      buffer.prepare(text)
    }
    precondition(buffer.offers == 1 && !buffer.pendingOffer)
    for _ in 0..<1000 {
      if buffer.preparedLength == limit { break }
      try await Task.sleep(for: .milliseconds(2))
    }
    let view = buffer.take(ReplyTypography.plain(text), coordinator: .init())
    precondition(view?.string == text && !buffer.pendingOffer)
    let pending = ParagraphBuffer(item: "t/live", width: 800)
    pending.prepare(String(prefix.dropLast(10)))
    pending.prepare(prefix)
    precondition(pending.pendingOffer)
    pending.prepare(prefix + "。")
    precondition(!pending.pendingOffer)
    try await Task.sleep(for: .milliseconds(160))
    precondition(pending.offers == 1)
    let next = prefix + "。\r\n" + String(repeating: "图", count: 1023) + "ab"
    pending.prepare(next)
    precondition(pending.offers == 1 && !pending.pendingOffer)
    pending.prepare(next + "c")
    precondition(pending.offers == 2)
    pending.stop()
    print("PASS paragraph cap, retained prefix, cancelled suffix and LF reset")
  }

  static func checkRetryQuestion() {
    let answer = Line(id: "t/r", kind: .agent, text: "已挂载的回答片段")
    let old = Line(id: "t/q", kind: .user, text: "é", photos: [Attachment(data: Data([1]))])
    let fresh = Line(id: "t/q", kind: .user, text: "e\u{301}", photos: [Attachment(data: Data([2]))])
    let previous = Line(id: "other/q", kind: .user, text: "上一轮")
    let source = answer.retryQuestion(old.id, in: [previous, fresh, answer], pending: "")
    precondition(source?.text.utf8.elementsEqual(fresh.text.utf8) == true)
    precondition(source?.photos.first?.id == fresh.photos.first?.id)
    precondition(answer.retryQuestion(previous.id, in: [previous, answer], pending: "") == nil)
    precondition(answer.retryQuestion(old.id, in: [previous, answer], pending: "") == nil)
    precondition(answer.retryQuestion(old.id, in: [fresh], pending: "") == nil)
    let renamed = Line(id: "t/new", kind: .user, text: "新问题")
    precondition(answer.retryQuestion(old.id, in: [fresh, renamed, answer], pending: "") == nil)
    precondition(answer.retryQuestion(renamed.id, in: [renamed, answer], pending: "")?.photos.isEmpty == true)
    let pending = Line(kind: .user, text: "待确认")
    precondition(answer.retryQuestion(pending.id, in: [pending, answer], pending: pending.id) != nil)
    let acp = Line(kind: .agent, text: "其他引擎")
    precondition(acp.retryQuestion(pending.id, in: [pending, acp], pending: "") != nil)
  }

  @MainActor static func main() async throws {
    checkDeferral()
    checkRetryQuestion()
    let app = NSApplication.shared
    UserDefaults.standard.set(1, forKey: "Tandem.recents.visibility")
    app.setActivationPolicy(.prohibited)
    checkStreamLine()
    await checkWaitingDots()
    try await checkPartialHandoff()
    try await checkParagraphLimit()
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
    // Keep enough measured history to evict six screens on the return test.
    let rounds = functional ? 40 : 1000
    let updates = functional ? 32 : 120
    for i in 0..<rounds {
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
    if functional {
      for _ in 0..<70 {
        if let feed = active(host), feed.stamp == chat.revision, !feed.visibleIDs.isEmpty { break }
        try await Task.sleep(for: .milliseconds(20))
      }
    } else {
      try await Task.sleep(for: .milliseconds(1400))
    }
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
      for i in 0..<updates {
        let part = i % 10 == 0 ? "\n\n**进度**\n\n" : "继续测试文字 "
        expected += part
        let start = functional ? nil : now()
        append(part)
        update()
        if let start { times.append(now() - start) }
        if i % 10 == 0 { await Task.yield() }
        precondition(chat.lines.last?.text == expected)
        if let mark, !pinned {
          precondition(f.reading?.id == mark.id && abs((f.reading?.offset ?? 0) - mark.offset) < 1)
        }
      }
      if !functional { report(pinned ? "tail" : "reading", times) }
      if !pinned {
        precondition(f.deferredThrough == chat.revision && f.incrementalUpdates - initial == updates)
        precondition(f.renderedText(for: "t/live") == shown)
        print("reading layout passes including speculative work", f.layoutPasses - passes)
        let index = f.incrementalUpdates
        f.contentView.scroll(to: NSPoint(x: 0, y: f.maximum))
        f.reflectScrolledClipView(f.contentView)
        precondition(f.incrementalUpdates == index + 1 && f.deferredThrough == nil)
        precondition(f.reading == nil && abs(f.maximum - f.y) < 1)
      }

    }
    precondition(f.incrementalUpdates - initial == updates + 1)
    print("PASS \(updates) visible patches, \(updates) deferred updates, one catch-up")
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
    // Offscreen deltas followed by a correction must converge even without scrolling back.
    f.contentView.scroll(to: NSPoint(x: 0, y: f.maximum - 2300))
    f.reflectScrolledClipView(f.contentView)
    append(" change", id: "next")
    update()
    precondition(f.deferredThrough != nil)
    let preparations = f.preparationRequests
    append(String(repeating: "中文🙂", count: 400), id: "next")
    update()
    append("尾", id: "next")
    update()
    for _ in 0..<24 { update() }
    precondition(f.preparationRequests == preparations + 2 && f.deferredThrough == chat.revision)
    chat.upsert(Line(id: "t/next", kind: .agent, text: "corrected"))
    update()
    precondition(f.deferredThrough == nil && f.renderedText(for: "t/next") == "corrected")
    precondition(!f.hasPreparedParagraph)
    print("PASS nested transactions and correction during freeze")
    // Visit the same reading position twice, with and without a pending
    // append. Keep the tail 40 pt below the viewport on both returns.
    do {
      let height = f.contentView.bounds.height
      func scroll(_ y: CGFloat) {
        f.contentView.scroll(to: NSPoint(x: 0, y: y))
        f.reflectScrolledClipView(f.contentView)
      }
      scroll(f.tailTop! - height - 40)
      // Newly measured history may have shifted the tail.
      scroll(f.tailTop! - height - 40)
      guard let mark = f.reading else { preconditionFailure("already following") }
      scroll(f.y - 6 * height) // Evict the destination from the prepared range.
      append(" resumed", id: "next")
      update()
      precondition(f.deferredThrough == chat.revision && f.renderedText(for: "t/next") == "corrected")
      let passes = f.layoutPasses
      let patches = f.incrementalUpdates
      scroll(f.tailTop! - height - 40)
      precondition(f.layoutPasses == passes + 1, "laid out a stale viewport before catch-up")
      precondition(f.incrementalUpdates == patches + 1 && f.deferredThrough == nil)
      precondition(f.stamp == chat.revision && f.renderedText(for: "t/next") == "corrected resumed")
      precondition(f.reading?.id == mark.id && abs((f.reading?.offset ?? .infinity) - mark.offset) < 1)
      print("PASS single layout on unpinned return into the tail recovery range")
    }
    // The shelf can hide this feed between a jump request and its SwiftUI
    // update. A jump has no transcript revision of its own.
    let revision = chat.revision
    guard let beforeHide = f.reading else { preconditionFailure("missing reading anchor") }
    for jump in [0, 1] {
      f.isHidden = true
      f.update(Timeline(chat: chat, pending: nil, arriving: nil, phase: .working,
        jump: jump, footer: f.footer, follow: .constant(false))) { _ in }
      precondition(f.reading?.id == beforeHide.id)
      f.isHidden = false
      f.resumeDisplay()
      precondition(f.stamp == revision && chat.revision == revision)
      if jump == 0 {
        precondition(f.reading?.id == beforeHide.id && abs((f.reading?.offset ?? .infinity) - beforeHide.offset) < 1)
      } else {
        precondition(f.reading == nil && abs(f.y - f.maximum) < 1 && !f.visibleIDs.isEmpty)
      }
    }
    print("PASS hidden feed preserves anchor until a same-revision jump")
    var blocks = ReplySlices()
    let code = "正文\n\n" + String(repeating: "中文🙂\n\n", count: 65) + "```swift\n"
    _ = blocks.render(code)
    let more = code + String(repeating: "let a = 1\n\n", count: 80)
    blocks.appendVerified(more)
    precondition(blocks.pieces.joined() == more && blocks.pieces.last!.contains("```swift"))
    blocks.appendVerified(more + "```\n\n收尾")
    precondition(blocks.pieces.joined() == more + "```\n\n收尾")
    // A short, visually expensive reply should yield the same sealed blocks
    // from arbitrarily small appends and from a single history load.
    let intro = "说明🙂\n\n"
    let table = "| 名称 | 次数 |\n| --- | --- |\n| 甲 | 1 |\n| 乙 | 2 |\n\n"
    let fence = "```swift\nlet name = \"你好\"\n\nprint(name)\n```\n"
    let mixed = intro + table + fence + "\n收尾"
    var live = ReplySlices(), history = ReplySlices()
    var prefix = ""
    for character in mixed {
      prefix.append(character)
      live.appendVerified(prefix)
      precondition(live.pieces.joined() == prefix)
    }
    precondition(mixed.utf8.count < 480 && history.render(mixed) == [intro, table, fence + "\n", "收尾"])
    precondition(live.pieces == history.pieces)
    precondition(live.render("修正") == ["修正"])
    // Finishing a short table may replace its wrapping text blocks with
    // fixed-pitch rows. Do not follow the new bottom while reading above it.
    let liveID = "t/table"
    add(.agent, table, liveID)
    update()
    f.contentView.scroll(to: NSPoint(x: 0, y: f.maximum))
    f.reflectScrolledClipView(f.contentView)
    func visibleTable(in view: NSView) -> SelectionView? {
      if let text = view as? SelectionView, text.isTable, text.string.hasPrefix("名称"),
        !text.visibleRect.isEmpty { return text }
      for child in view.subviews {
        if let table = visibleTable(in: child) { return table }
      }
      return nil
    }
    try await Task.sleep(for: .milliseconds(180))
    host.layoutSubtreeIfNeeded()
    precondition(f.reading == nil && visibleTable(in: f)?.tabularRows == 0)
    f.contentView.scroll(to: NSPoint(x: 0, y: f.maximum - 96))
    f.reflectScrolledClipView(f.contentView)
    guard let mark = f.reading else { preconditionFailure("lost reading position") }
    let tableRevision = chat.revision, settlements = f.settledReplies
    chat.event("item/completed", ["threadId": "demo", "turnId": "t",
      "item": ["type": "agentMessage", "id": "table", "text": table]], nil)
    append("late", id: "table")
    precondition(chat.revision == tableRevision && chat.lines.last?.text == table)
    chat.event("turn/completed", ["threadId": "demo",
      "turn": ["id": "t", "status": "completed"]], nil)
    precondition(!chat.running && chat.lastStatus == "completed")
    f.update(Timeline(chat: chat, pending: nil, arriving: nil, phase: .done,
      jump: 0, footer: f.footer, follow: .constant(false))) { _ in }
    precondition(f.settledReplies == settlements + 1 && f.tailTop == nil && f.deferredThrough == nil)
    precondition(f.renderedText(for: liveID).utf8.elementsEqual(table.utf8))
    try await Task.sleep(for: .milliseconds(180))
    host.layoutSubtreeIfNeeded()
    precondition(f.reading?.id == mark.id && abs((f.reading?.offset ?? 0) - mark.offset) < 1)
    precondition(visibleTable(in: f)?.tabularRows == 3)
    print("PASS table finalization preserves the reading anchor")
    print("PASS \(rounds * 3 + 1) lines, \(updates * 2) flushes, coalescing, invalidation, Markdown")
  }
}
