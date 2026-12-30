import AppKit
import SwiftUI

// Exercise production view hosting, notification navigation and streaming without
// ordering a window or opening an RPC. These are input/layout times, not FPS.
@main @MainActor struct InteractionReplay {
  static func main() async throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let root = URL(fileURLWithPath: CommandLine.arguments[1])
    let model = Model(), store = RecentStore()
    model.storage = root.appendingPathComponent("fixture.plist")
    let samples = (0..<8).map { Session(id: "offline-\($0)", title: "会话 \($0 + 1)", cwd: root.path) }
    model.snapshots[.codex] = Snapshot(info: "离线回放", canList: true, sessions: samples)
    let messages = (0..<80).flatMap { i in
      [Line(id: "s\(i)/q", kind: .user, text: "请核对第 \(i) 项"),
       Line(id: "s\(i)/a", kind: .agent, text: """
       第 \(i) 轮 **验证记录**，检查切换时能否继续输入。

       | 类型 | 进度 |
       | --- | ---: |
       | 已完成 | \(i) |
       | 待检查 | \(80-i) |

       ```swift
       let index = \(i)
       ```
       """)]
    }
    for session in samples {
      let tab = Chat(.codex, session, root.path)
      tab.ready = true
      tab.opened = true
      tab.historyReady = true
      tab.running = true
      tab.activeTurn = "t"
      tab.lines = messages + [Line(id: "t/live", kind: .agent, text: "")]
      model.register(tab)
    }
    let chats = model.tabs, active = chats[0]
    defer {
      store.stop()
      model.pendingSave?.cancel()
      for tab in chats { tab.close() }
      precondition(!app.windows.contains(where: \.isVisible))
    }
    model.chat = active
    let word = "需要再核对一下 👩🏽‍💻 Swift "
    let paragraph = CommandLine.arguments.contains("--paragraph")
    let draft = paragraph ? String(repeating: word, count: 1800) : String(repeating: word + "\n", count: 80)
    print("draft length (UTF-16)", draft.utf16.count, "single paragraph", paragraph)
    active.draft = draft
    let domain = "Tandem.Interaction." + UUID().uuidString
    let preferences = UserDefaults(suiteName: domain)!
    defer { preferences.removePersistentDomain(forName: domain) }
    let host = NSHostingView(rootView: Desk(model: model, index: store)
      .defaultAppStorage(preferences).frame(width: 1110, height: 720))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1110, height: 720),
      styleMask: .borderless, backing: .buffered, defer: true)
    window.contentView = host
    model.workspaceWindow = window
    func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
      if view.isHidden { return nil }
      if let target = view as? T { return target }
      for child in view.subviews {
        if let target = find(type, in: child) { return target }
      }
      return nil
    }
    func layout(_ n: Int) async throws {
      for _ in 0..<n {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(10))
      }
    }
    func snapshot(_ name: String) throws {
      precondition(!window.isVisible && !window.isKeyWindow)
      guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Issue("capture") }
      host.cacheDisplay(in: host.bounds, to: rep)
      guard let data = rep.representation(using: .png, properties: [:]) else { throw Issue("encode") }
      try data.write(to: root.appendingPathComponent(name + ".png"))
    }
    try await layout(18)
    guard let editor = find(MessageView.self, in: host), editor.chat === active,
      let feed = find(FeedScroll.self, in: host), feed.maximum > 1000 else { throw Issue("mount") }
    precondition(window.makeFirstResponder(editor))
    let caret = NSRange(location: 2, length: 2)
    editor.setSelectedRange(caret)
    // Reverse both panels before their springs settle, crossing the width
    // where the inspector changes from an overlay to a docked pane.
    let normalWidth = feed.bounds.width
    for hidden in [true, false, true, false] {
      preferences.set(hidden ? -1 : 1, forKey: "Tandem.recents.visibility")
      try await layout(3)
      guard (feed.bounds.width > normalWidth + 1) == hidden else { throw Issue("sidebar reflow") }
      let wide = feed.bounds.width
      model.commands.send(.inspector(.activity))
      try await layout(3)
      guard active.inspector == .activity, (feed.bounds.width < wide - 1) == hidden else {
        throw Issue("inspector docking")
      }
      model.commands.send(.inspector(.activity))
      try await layout(3)
      guard active.inspector == nil, feed.bounds.width == wide, window.firstResponder === editor,
        find(FeedScroll.self, in: host) === feed, editor.selectedRange() == caret, editor.string == draft
      else { throw Issue("panel reversal lost content or focus") }
    }
    try await layout(30)
    precondition(feed.bounds.width == normalWidth)
    print("PASS sidebar reversals, inspector docking and overlay, stable composer focus and selection")
    func scroll(_ dy: CGFloat) {
      feed.contentView.scroll(to: NSPoint(x: 0, y: min(feed.maximum, max(0, feed.y + dy))))
      feed.reflectScrolledClipView(feed.contentView)
    }
    scroll(-1300)
    try await layout(15)
    guard let saved = feed.reading else { throw Issue("missing reading position") }
    precondition(store.openNotice(chats[1].id))
    try await layout(6)
    precondition(model.chat === chats[1])
    model.commands.send(.goBack)
    try await layout(12)
    guard model.chat === active, window.firstResponder === editor,
      editor.selectedRange() == caret, editor.string == draft, feed.reading?.id == saved.id else { throw Issue("return") }
    print("PASS notice and back, selected draft, original reading row")
    try snapshot("before")
    let phases = ["reading", "scrolling", "following"]
    var expected = "", written = ""
    func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    func ms(_ start: UInt64) -> Double { Double(now() - start) / 1e6 }
    func report(_ label: String, _ timings: [Double]) {
      let sorted = timings.sorted()
      print(label, "n", timings.count, "ms p50/p95/max",
        [0.5, 0.95, 1].map { String(format: "%.3f", sorted[Int(ceil($0 * Double(sorted.count))) - 1]) })
    }
    let parts = ["**当前步骤** ", "边输入边检查。", "\n\n| 类型 | 进度 |\n| --- | --- |\n", "| 交互 | 正常 |\n", "\n```swift\n", "print(42)\n", "```\n\n"]
    for phase in phases.indices {
      var edits = [Double](), moves = [Double](), waits = [Double]()
      if phase == 2 {
        precondition(feed.returnToLatest())
        try await layout(4)
      }
      for i in 0..<70 {
        let chunk = parts[i % parts.count]
        expected += chunk
        for c in chats {
          c.event("item/agentMessage/delta", ["threadId": c.sessionID, "turnId": "t", "itemId": "live", "delta": chunk], nil)
        }
        active.flushText()
        let start = now()
        if phase == 1 { scroll(i % 28 < 14 ? -96 : 96) }
        moves.append(ms(start))
        let before = now()
        let key = i % 2 == 0 ? "字" : "a"
        written += key
        editor.insertText(key, replacementRange: editor.selectedRange())
        host.layoutSubtreeIfNeeded()
        edits.append(ms(before))
        let sent = now()
        try await Task.sleep(for: .milliseconds(9))
        waits.append(ms(sent) - 9)
      }
      report("\(phases[phase]) editing + layout", edits)
      if phase == 1 { report("native scroll", moves) }
      report("run loop lateness", waits)
      if phase == 0 {
        guard let current = feed.reading, current.id == saved.id, abs(current.offset - saved.offset) <= 2
        else { throw Issue("lost line") }
      }
    }
    try await layout(20)
    for c in chats {
      c.flushText()
      precondition(c.lines.last?.text.utf8.elementsEqual(expected.utf8) == true && !c.rpc.connected)
    }
    let full = (draft as NSString).replacingCharacters(in: caret, with: written)
    guard active.draft.utf8.elementsEqual(full.utf8), editor.string.utf8.elementsEqual(full.utf8),
      feed.y >= feed.maximum - 1, feed.reading == nil else { throw Issue("drift or dropped text") }
    try snapshot("tail")
    print("PASS 8 chats, native input, reading, scrolling, latest, byte-exact text; all windows invisible")
  }
}
