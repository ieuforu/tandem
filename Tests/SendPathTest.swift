import SwiftUI

// In-memory double. Sending is impossible outside this process, even on a failed assertion.
@MainActor final class RPC {
  var experimentalSearch = false
  var images = false
  var connected = true
  var onEvent: ((String, JSON, Any?) -> Void)?
  var onLoss: ((String) -> Void)?
  func connect(_ engine: Engine, cwd: String) async throws { throw Issue("unexpected connect") }
  func close() { connected = false }
  func send(_ payload: JSON) { preconditionFailure("unexpected notification") }
  var resume: CheckedContinuation<Void, Error>?
  var start: CheckedContinuation<Void, Error>?
  var submitted = [String]()
  func call(_ method: String, _ params: JSON, timeout: Int = 45) async throws -> JSON {
    precondition(params.str("threadId") == "demo")
    switch method {
    case "thread/resume":
      try await withCheckedThrowingContinuation { resume = $0 }
      return ["thread": ["id": "demo"]]
    case "turn/start":
      submitted.append(params.rows("input").last?.str("text") ?? "")
      try await withCheckedThrowingContinuation { start = $0 }
      return ["turn": ["id": "t", "status": "inProgress"]]
    default: preconditionFailure("unexpected RPC \(method)")
    }
  }
  func emit(_ method: String, _ params: JSON) {
    onEvent?(method, params.merging(["threadId": "demo", "turnId": "t"]) { _, v in v }, nil)
  }
}

@main struct SendPathTest {
  @MainActor static func main() {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    Task { @MainActor in
      do { try await run(); exit(0) } catch { print("FAIL", error.localizedDescription); exit(1) }
    }
    app.run()
  }
  @MainActor static func run() async throws {
    let root = CommandLine.arguments[1]
    let chat = Chat(.codex, Session(id: "demo", title: "fixture", cwd: root), root)
    let rpc = chat.rpc
    chat.ready = true
    chat.opened = true
    chat.historyReady = true
    chat.lines = (0..<3000).map { Line(id: "old/\($0)", kind: .agent, text: "历史 \($0)") }
    let host = NSHostingView(rootView: Conversation(chat: chat, collapsed: false, meter: Meter()))
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 840, height: 680),
      styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.orderFront(nil)
    defer { window.orderOut(nil); chat.close() }
    func find<T: NSView>(_ type: T.Type, in node: NSView) -> T? {
      if let v = node as? T { return v }
      for child in node.subviews { if let v = find(type, in: child) { return v } }
      return nil
    }
    func wait(_ note: String, _ done: () -> Bool) async throws {
      let until = CACurrentMediaTime() + 4
      while !done() {
        if CACurrentMediaTime() > until { throw Issue("timeout: " + note) }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(5))
      }
    }
    try await wait("native editor and feed") {
      find(MessageView.self, in: host)?.send != nil && find(FeedScroll.self, in: host)?.stamp == chat.revision
    }
    let defaults = UserDefaults.standard
    let old = defaults.object(forKey: "Tandem.commandReturn")
    defer { defaults.set(old, forKey: "Tandem.commandReturn") }
    defaults.set(false, forKey: "Tandem.commandReturn")
    let editor = find(MessageView.self, in: host)!
    let feed = find(FeedScroll.self, in: host)!
    func type(_ text: String) {
      editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
      precondition(chat.draft == text)
    }
    func pressReturn(_ flags: NSEvent.ModifierFlags = [], repeating: Bool = false) {
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: "\r",
        charactersIgnoringModifiers: "\r", isARepeat: repeating, keyCode: 36)!
      editor.keyDown(with: event)
    }
    func projected() -> Bool { (feed.deferredThrough ?? feed.stamp) == chat.revision }
    func promptCount() -> Int { feed.visibleIDs.filter { $0.hasPrefix("m/") || $0 == "landing" }.count }
    // Keyboard navigation can leave the composer without an outside mouse event.
    precondition(MessageView.focus(chat, in: host) && window.firstResponder === editor)
    let undo = editor.undoManager!
    precondition(undo !== window.undoManager && undo !== MessageView().undoManager)
    type("undo fixture")
    editor.breakUndoCoalescing()
    try await wait("close typing group") { undo.groupingLevel == 0 }
    func checkHistory(_ value: String, redo: Bool, line: Int = #line) throws {
      guard editor.string == value, chat.draft == value, undo.canRedo == redo else {
        throw Issue("history at \(line): text=\(editor.string), draft=\(chat.draft), "
          + "canUndo=\(undo.canUndo), canRedo=\(undo.canRedo), level=\(undo.groupingLevel)")
      }
    }
    try checkHistory("undo fixture", redo: false)
    precondition(undo.canUndo)
    undo.undo()
    try checkHistory("", redo: true)
    undo.redo()
    try checkHistory("undo fixture", redo: false)
    undo.undo()
    try checkHistory("", redo: true)
    print("PASS native undo and redo update only the active draft")
    editor.setMarkedText("周末", selectedRange: NSRange(location: 2, length: 0),
      replacementRange: NSRange(location: 0, length: 0))
    editor.syncDraft("")
    precondition(editor.hasMarkedText() && editor.string == "周末")
    editor.finishComposition()
    precondition(!editor.hasMarkedText() && chat.draft == "周末")
    precondition(window.makeFirstResponder(nil))
    precondition(MessageView.focus(chat, in: host) && window.firstResponder === editor)
    editor.setSelectedRange(NSRange(location: 2, length: 0))
    pressReturn(.shift)
    pressReturn(repeating: true)
    precondition(chat.draft == "周末\n" && !chat.running && rpc.submitted.isEmpty)
    print("PASS composing across focus changes, Shift-Return and repeated Return")
    defaults.set(true, forKey: "Tandem.commandReturn")
    pressReturn()
    precondition(chat.draft == "周末\n\n" && !chat.running && rpc.submitted.isEmpty)
    // The optimistic row must survive beyond the 420 ms arrival animation.
    for phase in ["resume", "start", "ok"] {
      type(phase)
      editor.breakUndoCoalescing()
      precondition(undo.canUndo)
      pressReturn(phase == "resume" ? .command : [])
      defaults.set(false, forKey: "Tandem.commandReturn")
      precondition(chat.running && chat.draft.isEmpty)
      try await wait("waiting to resume") { rpc.resume != nil && editor.string.isEmpty }
      precondition(!undo.canUndo && !undo.canRedo)
      try await Task.sleep(for: .milliseconds(550))
      try await wait("slow resume placeholder") { promptCount() == 1 }
      precondition(chat.lines.count == 3000)
      let resume = rpc.resume!
      rpc.resume = nil
      if phase == "resume" {
        type("draft")
        resume.resume(throwing: Issue("resume rejected"))
      } else {
        resume.resume()
        try await wait("one committed prompt") {
          rpc.start != nil && projected() && promptCount() == 1 && chat.lines.count == 3001
        }
        precondition(chat.lines.last?.text == phase && rpc.submitted.last == phase)
        let start = rpc.start!
        rpc.start = nil
        if phase == "ok" { start.resume(); break }
        type("draft")
        start.resume(throwing: Issue("start rejected"))
      }
      try await wait("restore draft and remove failed prompt") {
        !chat.running && chat.lines.count == 3000 && promptCount() == 0 &&
          chat.draft == phase + "\ndraft" && editor.string == chat.draft
      }
      print("PASS", phase, "failure restored both drafts, no ghost prompt")
    }
    try await wait("active turn") { chat.activeTurn == "t" }
    rpc.emit("item/completed", ["item": ["id": "user", "type": "userMessage",
      "content": [["type": "text", "text": "ok"]]]] as JSON)
    rpc.emit("item/started", ["item": ["id": "live", "type": "agentMessage", "text": "开头"]])
    try await wait("server echo") { projected() && feed.renderedText(for: "t/live") == "开头" }
    precondition(chat.lines.filter { $0.kind == .user }.count == 1 && promptCount() == 1)
    print("PASS slow resume, local insertion and server echo each showed one prompt")
    var expected = "开头"
    var times = [Double]()
    func delta(_ text: String, tool: Bool = false) async throws {
      let start = CACurrentMediaTime()
      let event = tool ? "item/commandExecution/outputDelta" : "item/agentMessage/delta"
      rpc.emit(event, ["itemId": tool ? "cmd" : "live", "delta": text])
      chat.flushText()
      // Measure only through forced synchronous layout. Scheduling, GPU composition and
      // any asynchronous fallback are excluded. Report sample coverage explicitly.
      host.layoutSubtreeIfNeeded()
      if projected() { times.append((CACurrentMediaTime() - start) * 1000) }
      else { try await wait("SwiftUI published revision") { projected() } }
      try await Task.sleep(for: .milliseconds(5))
      if !tool {
        expected += text
        precondition(chat.lines.last?.text == expected)
      }
    }
    let batches = 50
    func report(_ label: String, hits: Int) {
      let sorted = times.sorted()
      guard !sorted.isEmpty else {
        print(label, "hits \(hits)/\(batches), no synchronous samples")
        return
      }
      let p95 = sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1]
      print(label, "hits \(hits)/\(batches), synchronous n=\(times.count), p50/p95 ms",
        String(format: "%.2f / %.2f", sorted[sorted.count/2], p95))
      times.removeAll()
    }
    let initial = feed.incrementalUpdates
    for _ in 0..<batches { try await delta("连续追加 ") }
    precondition(feed.renderedText(for: "t/live") == expected)
    let visible = feed.incrementalUpdates - initial
    report("visible", hits: visible)
    func scroll(_ y: CGFloat) {
      feed.contentView.scroll(to: NSPoint(x: 0, y: y))
      feed.reflectScrolledClipView(feed.contentView)
    }
    scroll(feed.maximum - 2400)
    try await Task.sleep(for: .milliseconds(250))
    guard let anchor = feed.reading else { throw Issue("missing reading anchor") }
    let frozen = expected
    var deferred = 0
    for _ in 0..<batches {
      try await delta("后台内容 ")
      guard feed.reading?.id == anchor.id, abs((feed.reading?.offset ?? 0) - anchor.offset) < 1
      else { throw Issue("reading position moved") }
      if feed.deferredThrough == chat.revision && feed.renderedText(for: "t/live") == frozen {
        deferred += 1
      }
    }
    report("deferred", hits: deferred)
    let beforeJump = feed.incrementalUpdates
    scroll(feed.maximum)
    try await wait("return to bottom") { feed.reading == nil && feed.renderedText(for: "t/live") == expected }
    let catchup = feed.incrementalUpdates - beforeJump
    print("catch-up", catchup, "text matched, reading anchor stable")
    rpc.emit("item/completed", ["item": ["id": "live", "type": "agentMessage", "text": expected]])
    rpc.emit("item/started", ["item": ["id": "cmd", "type": "commandExecution",
      "command": "demo", "status": "inProgress"]])
    try await wait("tool ready") { projected() }
    let beforeTools = feed.toolUpdates
    for _ in 0..<batches { try await delta("line\n", tool: true) }
    let tools = feed.toolUpdates - beforeTools
    report("tool", hits: tools)
    precondition(chat.lines.last?.text == "demo\n" + String(repeating: "line\n", count: batches))
    rpc.emit("turn/completed", ["turn": ["id": "t", "status": "completed"]])
    try await wait("completed") { !chat.running && projected() }
    precondition(chat.lastStatus == "completed" && chat.draft.isEmpty && rpc.submitted == ["start", "ok"])
    guard visible == batches && deferred == batches && catchup == 1 && tools == batches
    else { throw Issue("composer send did not use all three fast paths") }
    print("PASS native composer, streaming, offscreen catch-up and tool output")
  }
}
