import SwiftUI

// Feed actual agent deltas to a visible, still-growing code block. Force a
// flush per sample to separate the synchronous cost from display cadence.
@main struct FenceTest {
  static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
  static func report(_ label: String, _ samples: [Double]) {
    let sorted = samples.sorted()
    let values = [0.5, 0.95, 0.99, 1].map {
      String(format: "%.3f", sorted[Int(ceil(Double(sorted.count) * $0)) - 1])
    }
    print(label, "ms p50,p95,p99,max", values, ">16.67", samples.filter { $0 > 16.67 }.count)
  }

  @MainActor static func main() async throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let root = CommandLine.arguments[1]
    let count = Int(CommandLine.arguments[2])!
    let reading = CommandLine.arguments.contains("--reading")
    let prose = CommandLine.arguments.contains("--paragraph")
    let split = CommandLine.arguments.contains("--split")
    let wide = CommandLine.arguments.contains("--wide")
    let crlf = CommandLine.arguments.contains("--crlf")
    let showNumbers = UserDefaults.standard.bool(forKey: "Tandem.showCodeNumbers")
    if let option = CommandLine.arguments.firstIndex(of: "-Tandem.showCodeNumbers") {
      precondition(CommandLine.arguments[option + 1] == (showNumbers ? "YES" : "NO"))
    }
    let newline = crlf ? "\r\n" : "\n"
    let prefix = prose ? "" : "这是代码。" + newline + newline + "```swift" + newline
    func sample(_ i: Int) -> String {
      if prose { return "继续\(i)🙂 " }
      let extra = wide ? String(repeating: "x", count: 150) : ""
      return "let value_\(i) = \(i) // 中文测试" + extra + newline
    }
    var source = (0..<count).map(sample).joined()
    let chat = Chat(.codex, Session(id: "demo", title: "测试", cwd: root), root)
    chat.ready = true
    chat.opened = true
    chat.historyReady = true
    chat.running = true
    chat.activeTurn = "t"
    chat.lines = [Line(id: "t/live", kind: .agent, text: prefix + source)]
    let host = NSHostingView(rootView: Conversation(chat: chat, collapsed: false, meter: Meter())
      .background(Color(nsColor: .textBackgroundColor)))
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1050, height: 740),
      styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.orderFront(nil)
    defer { chat.close(); window.orderOut(nil) }
    func find<T: NSView>(_ type: T.Type, in v: NSView, matching: (T) -> Bool = { _ in true }) -> T? {
      if let item = v as? T, matching(item) { return item }
      for child in v.subviews {
        if let item = find(type, in: child, matching: matching) { return item }
      }
      return nil
    }
    func draw() {
      host.layoutSubtreeIfNeeded()
      host.displayIfNeeded()
    }
    try await Task.sleep(for: .milliseconds(500))
    draw()
    let feed = find(FeedScroll.self, in: host)!
    let editor = find(MessageView.self, in: host)!
    if reading {
      feed.contentView.scroll(to: NSPoint(x: 0, y: feed.maximum - 400))
      feed.reflectScrolledClipView(feed.contentView)
      try await Task.sleep(for: .milliseconds(180))
      draw()
    }
    let mark = feed.reading
    precondition(reading == (mark != nil))
    func codeView() -> SelectionView? {
      find(SelectionView.self, in: feed) {
        !$0.visibleRect.isEmpty && (prose ? $0.string.hasPrefix("继续0") : $0.isCode)
      }
    }
    let code = codeView()!
    // Keep glyph lookups outside the timing loop. CRLF is one line ending,
    // and the Chinese comment can change TextKit's fallback font metrics.
    func checkLineNumbers(_ rows: Int) {
      guard !prose && showNumbers else {
        precondition(code.codeGutter == 0 && code.codeLineStarts.isEmpty)
        return
      }
      precondition(code.codeGutter > 12 && abs(code.textContainerOrigin.x - code.codeGutter) < 0.5)
      let starts = code.codeLineStarts
      precondition(starts.count == rows, "expected \(rows) numbered lines, got \(starts.count)")
      let manager = code.layoutManager!
      let text = code.string as NSString
      for row in [0, rows / 2, count - 1, rows - 1] {
        let location = text.range(of: "let value_\(row) =").location
        precondition(location != NSNotFound)
        let glyph = manager.glyphIndexForCharacter(at: location)
        let frame = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        precondition(abs(starts[row] - frame.minY) < 0.5, "misaligned number on line \(row + 1)")
      }
    }
    checkLineNumbers(count)
    let initialGutter = code.codeGutter
    let key = prose ? "继续" : "value_"
    let identifier = (code.string as NSString).range(of: key + "\(count - 1)")
    precondition(identifier.location != NSNotFound)
    let rail = code.enclosingScrollView
    if wide {
      guard let rail, rail !== feed else { preconditionFailure("missing horizontal scroll") }
      rail.contentView.scroll(to: NSPoint(x: 137, y: 0))
      rail.reflectScrolledClipView(rail.contentView)
    }
    precondition(window.makeFirstResponder(editor))
    editor.setMarkedText("周末", selectedRange: NSRange(location: 2, length: 0),
      replacementRange: NSRange(location: 0, length: 0))
    code.setSelectedRange(identifier)
    func check() {
      precondition(window.firstResponder === editor && editor.hasMarkedText() && editor.string == "周末")
      precondition(feed.stamp == chat.revision && codeView() === code && code.selectedRange() == identifier)
      precondition(code.bounds.width < 3_000)
      if wide { precondition(abs(rail!.contentView.bounds.minX - 137) <= 1) }
      else { precondition(code.enclosingScrollView === feed) }
      if let mark {
        precondition(feed.reading?.id == mark.id && abs((feed.reading?.offset ?? 0) - mark.offset) < 1)
      } else {
        precondition(feed.reading == nil && abs(feed.y - feed.maximum) < 1)
      }
    }
    let timeline = Timeline(chat: chat, pending: nil, arriving: nil, phase: .working,
      jump: 0, footer: feed.footer, follow: .constant(true))
    func append(_ text: String) {
      chat.event("item/agentMessage/delta", ["threadId": "demo", "turnId": "t", "itemId": "live",
        "delta": text], nil)
      chat.flushText()
      feed.update(timeline) { _ in }
    }
    var patches = [Double](), draws = [Double](), total = [Double]()
    feed.resetScrollProbe()
    print(prose ? "paragraph" : "open fence", count, "items", source.utf8.count, "bytes",
      reading ? "reading" : "following", "line numbers", !prose && showNumbers, crlf ? "CRLF" : "LF")
    let steps = count == 5 ? 2 : 80
    for i in count..<(count + steps) {
      let text = sample(i)
      source += text
      let start = now()
      append(text)
      let mid = now()
      draw()
      let end = now()
      total.append(end - start)
      patches.append(mid - start)
      draws.append(end - mid)
      check()
      try await Task.sleep(for: .milliseconds(6))
    }
    report("sync", total)
    report("append", patches)
    report("draw", draws)
    feed.reportScrollProbe()
    checkLineNumbers(count + steps)
    if !prose && showNumbers && String(count + steps).count > String(count).count {
      precondition(code.codeGutter > initialGutter, "line number column did not grow for the extra digit")
    }
    let closing = (prose ? "" : "```") + newline + newline + "完成"
    if split {
      for _ in 0..<2 {
        append("`")
        draw()
        check()
        precondition(code.string.utf8.elementsEqual(source.dropLast().utf8))
        try await Task.sleep(for: .milliseconds(6))
      }
    }
    let start = now()
    append(split ? String(closing.dropFirst(2)) : closing)
    draw()
    print("finish", now() - start)
    check()
    try await Task.sleep(for: .milliseconds(300))
    draw()
    check()
    precondition(chat.lines.last?.text.utf8.elementsEqual((prefix + source + closing).utf8) == true)
    let expected = prose ? source : String(source.dropLast())
    precondition(code.string.utf8.elementsEqual(expected.utf8))
    checkLineNumbers(count + steps)
    let manager = code.layoutManager!
    if !prose && code.string.utf8.count < 60_000 {
      precondition(manager.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil) != nil)
    }
    if !reading && !wide {
      let range = (code.string as NSString).range(of: key + "\(count + steps - 1)")
      let last = manager.boundingRect(forGlyphRange: manager.glyphRange(forCharacterRange: range,
        actualCharacterRange: nil), in: code.textContainer!)
        .offsetBy(dx: code.textContainerOrigin.x, dy: code.textContainerOrigin.y)
      precondition(code.visibleRect.contains(last))
    }
    let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: bitmap)
    let kind = prose ? "paragraph" : "code"
    let suffix = !prose && showNumbers ? "-numbered" : ""
    let url = URL(fileURLWithPath: root).appendingPathComponent("\(kind)-\(count)-\(reading)-\(wide)\(suffix).png")
    try bitmap.representation(using: .png, properties: [:])!.write(to: url)
    print("PASS", kind, "stable document, selection, composition, content, viewport and finalization")
  }
}
