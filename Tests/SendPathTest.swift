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
  @MainActor static func checkWorkspaceBytes(_ root: String) {
    // This model has no selected tab, so restoring cannot start any agent.
    let model = Model()
    model.storage = URL(fileURLWithPath: root).appendingPathComponent("saved-drafts.plist")
    let first = Chat(.codex, nil, root)
    let second = Chat(.codex, nil, root)
    let restored = Model()
    restored.storage = model.storage
    defer {
      model.pendingSave?.cancel()
      restored.pendingSave?.cancel()
      for tab in model.tabs + restored.tabs { tab.close() }
    }
    first.draft = "代码 é"
    second.draft = first.draft
    model.register(first)
    model.register(second)
    model.pendingSave?.cancel()
    model.pendingSave = nil
    second.draft = "代码 e\u{301}"
    precondition(model.pendingSave != nil)
    model.pendingSave?.cancel()
    model.pendingSave = nil
    second.draft = "代码 e\u{301}"
    precondition(model.pendingSave == nil)
    precondition(model.save())
    restored.restore()
    precondition(!restored.saveError && restored.tabs.count == 2 && restored.chat == nil)
    precondition(restored.tabs[0].draft.utf8.elementsEqual(first.draft.utf8))
    precondition(restored.tabs[1].draft.utf8.elementsEqual(second.draft.utf8))
    print("PASS byte-aware save scheduling and separate restored drafts")
  }
  @MainActor static func checkDraftImages(_ chat: Chat) {
    let original = Attachment(data: Data([65]))
    let existing = Attachment(data: Data([68]))
    let source = Line(id: "t/q", kind: .user, text: "图片", photos: [original])
    for quoteFirst in [false, true] {
      chat.draft = "草稿"
      chat.photos = [existing]
      MessageTools.insertInDraft(source, quoted: quoteFirst, chat: chat)
      MessageTools.insertInDraft(source, quoted: false, chat: chat)
      let all = chat.photos
      precondition(all.map(\.data) == [existing.data, original.data, original.data])
      precondition(all[0].id == existing.id && Set(all.map(\.id)).count == 3)
      precondition(!all.contains { $0.id == original.id })
      for i in [1, 2] {
        chat.photos = all
        chat.photos.removeAll { $0.id == all[i].id }
        precondition(chat.photos.map(\.id) == [existing.id, all[3 - i].id])
        let payload = chat.payload(chat.draft, chat.photos)
        precondition(payload.count == 3 && payload[2].str("text") == chat.draft)
        precondition(payload[1].str("url") == original.input(codex: true).str("url"))
      }
      precondition(chat.draft.hasPrefix("草稿\n\n") && !chat.running && chat.rpc.submitted.isEmpty)
    }
    chat.draft = "已有内容\n\n"
    chat.photos = []
    MessageTools.insertInDraft(Line(kind: .user, text: "", photos: [original]), quoted: true, chat: chat)
    precondition(chat.draft == "已有内容\n\n" && chat.photos.count == 1)
    MessageTools.insertInDraft(Line(kind: .agent, text: "下一段"), quoted: true, chat: chat)
    precondition(chat.draft == "已有内容\n\n> 下一段\n\n")
    chat.draft = ""
    chat.photos = []
  }
  @MainActor static func run() async throws {
    let root = CommandLine.arguments[1]
    checkWorkspaceBytes(root)
    let chat = Chat(.codex, Session(id: "demo", title: "fixture", cwd: root), root)
    checkDraftImages(chat)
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
    precondition(!editor.isRichText && editor.registeredDraggedTypes.contains(.fileURL))
    let feed = find(FeedScroll.self, in: host)!
    func type(_ text: String) {
      editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
      precondition(chat.draft.utf8.elementsEqual(text.utf8))
    }
    func pressReturn(_ flags: NSEvent.ModifierFlags = [], repeating: Bool = false) {
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: "\r",
        charactersIgnoringModifiers: "\r", isARepeat: repeating, keyCode: 36)!
      if flags == .command {
        precondition(window.makeFirstResponder(editor))
        precondition(editor.performKeyEquivalent(with: event))
      } else {
        editor.keyDown(with: event)
      }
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
      guard editor.string.utf8.elementsEqual(value.utf8), chat.draft.utf8.elementsEqual(value.utf8),
        undo.canRedo == redo else {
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
    let initialDraft = "草稿🙂"
    type(initialDraft)
    editor.breakUndoCoalescing()
    try await wait("close initial draft") { undo.groupingLevel == 0 }
    editor.setSelectedRange(NSRange(location: 0, length: initialDraft.utf16.count))
    window.makeFirstResponder(nil)
    let excerpt = Line(kind: .agent, text: "第一行\r\n\r\n尾行")
    MessageTools.insertInDraft(excerpt, quoted: true, chat: chat, window: window)
    try await wait("close quote") { undo.groupingLevel == 0 }
    let withQuote = initialDraft + "\n\n> 第一行\n> \n> 尾行\n\n"
    try checkHistory(withQuote, redo: false)
    undo.undo()
    try checkHistory(initialDraft, redo: true)
    undo.redo()
    try checkHistory(withQuote, redo: false)
    undo.undo()
    undo.undo()
    try checkHistory("", redo: true)
    precondition(window.makeFirstResponder(editor))
    print("PASS quoting appends after a selection, handles CRLF and preserves typing history")
    // Replace a whole selection in one edit. The two strings compare
    // equal in Swift, but both the source and undo history must change.
    for (oldText, newText) in [("é", "e\u{301}"), ("a\u{340}", "a\u{300}")] {
      chat.draft = oldText
      editor.syncDraft(oldText)
      type(newText)
      editor.breakUndoCoalescing()
      try await wait("close Unicode edit") { undo.groupingLevel == 0 }
      try checkHistory(newText, redo: false)
      editor.syncDraft(newText)
      precondition(undo.canUndo)
      undo.undo()
      try checkHistory(oldText, redo: true)
      undo.redo()
      try checkHistory(newText, redo: false)
      chat.draft = oldText
      editor.syncDraft(oldText)
      try checkHistory(oldText, redo: false)
      precondition(!undo.canUndo && rpc.submitted.isEmpty)
    }
    chat.draft = ""
    editor.syncDraft("")
    print("PASS UTF8 replacement, undo, redo and external draft sync")
    // Restoration can race the first uncommitted character in a new draft.
    // Some input methods publish marked text eagerly, others only on commit.
    editor.setMarkedText("明", selectedRange: NSRange(location: 1, length: 0),
      replacementRange: NSRange(location: 0, length: 0))
    let restored = "上个请求 e\u{301} 🙂"
    chat.draft = [restored, chat.draft].filter { !$0.isEmpty }.joined(separator: "\n")
    editor.syncDraft(chat.draft)
    precondition(editor.hasMarkedText() && editor.string == "明")
    editor.finishComposition()
    precondition(chat.draft.utf8.elementsEqual((restored + "\n明").utf8))
    precondition(editor.string.utf8.elementsEqual(chat.draft.utf8) && !undo.canUndo && !undo.canRedo)
    chat.draft = ""
    editor.syncDraft("")
    print("PASS restored prompt and marked text survive in one draft")
    // Reject between edits without yielding a SwiftUI frame. The first
    // send must reveal the restored prompt, even with a fresh keystroke.
    do {
      let original = editor.send
      defer { editor.send = original }
      let button = ComposerSender()
      button.bind(editor, firstPhoto: nil)
      var sent = [String]()
      editor.send = {
        sent.append(chat.draft)
        chat.draft = ""
        chat.photos = []
      }
      for mode in ["return", "command", "button"] {
        func send() {
          if mode == "button" { button.submit(chat) }
          else { pressReturn(mode == "command" ? .command : []) }
        }
        type("下一段")
        chat.draft = "\tfirst e\u{301}\r\n\n" + chat.draft
        editor.insertText("🙂", replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        let expected = "\tfirst e\u{301}\r\n\n下一段🙂"
        let count = sent.count
        send()
        precondition(sent.count == count && chat.draft.utf8.elementsEqual(expected.utf8))
        precondition(editor.string.utf8.elementsEqual(expected.utf8) && !undo.canUndo)
        send()
        precondition(sent.count == count + 1 && sent.last!.utf8.elementsEqual(expected.utf8))
        precondition(editor.string.isEmpty && chat.draft.isEmpty)
      }
      let photo = Attachment(data: Data([1]))
      chat.photos = [photo]
      pressReturn()
      precondition(sent.count == 4 && chat.photos.isEmpty)
      chat.photos = [photo]
      button.submit(chat)
      precondition(sent.count == 4 && chat.photos.first?.id == photo.id)
      button.bind(editor, firstPhoto: photo.id)
      button.submit(chat)
      precondition(sent.count == 5 && chat.photos.isEmpty)
      chat.photos = [Attachment(data: photo.data)]
      pressReturn()
      precondition(sent.count == 6 && chat.photos.isEmpty && rpc.submitted.isEmpty)
    }
    print("PASS Return, Command-Return and buttons reveal rejected drafts before resending")
    editor.setMarkedText("周末", selectedRange: NSRange(location: 2, length: 0),
      replacementRange: NSRange(location: 0, length: 0))
    editor.syncDraft("")
    precondition(editor.hasMarkedText() && editor.string == "周末")
    precondition(!MessageView.automaticFocusAllowed(in: window))
    let late = MessageView(frame: NSRect(x: 0, y: 0, width: 40, height: 20))
    late.chat = chat
    host.addSubview(late)
    try await Task.sleep(for: .milliseconds(30))
    precondition(window.firstResponder === editor && editor.hasMarkedText() && editor.string == "周末")
    late.removeFromSuperview()
    editor.finishComposition()
    precondition(MessageView.automaticFocusAllowed(in: window))
    precondition(!editor.hasMarkedText() && chat.draft == "周末")
    precondition(window.makeFirstResponder(nil))
    precondition(MessageView.focus(chat, in: host) && window.firstResponder === editor)
    editor.setSelectedRange(NSRange(location: 2, length: 0))
    pressReturn(.shift)
    pressReturn(repeating: true)
    precondition(chat.draft == "周末\n" && !chat.running && rpc.submitted.isEmpty)
    pressReturn(.option)
    precondition(chat.draft == "周末\n\n" && !chat.running && rpc.submitted.isEmpty)
    print("PASS composing across focus changes, Shift/Option-Return and repeated Return")
    defaults.set(true, forKey: "Tandem.commandReturn")
    pressReturn()
    precondition(chat.draft == "周末\n\n\n" && !chat.running && rpc.submitted.isEmpty)
    try await wait("send preference reaches accessibility hint") {
      editor.accessibilityHelp()?.contains("Command") == true
    }
    // The optimistic row must survive beyond the 420 ms arrival animation.
    for phase in ["resume", "start", "ok"] {
      type(phase)
      editor.breakUndoCoalescing()
      precondition(undo.canUndo)
      pressReturn(phase == "resume" ? .command : [])
      defaults.set(false, forKey: "Tandem.commandReturn")
      precondition(chat.running && chat.draft.isEmpty && editor.string.isEmpty)
      guard let user = chat.pendingUser else { throw Issue("missing optimistic prompt") }
      let originalRevision = chat.revision
      precondition(user.text == phase && !user.id.isEmpty && chat.promptID.isEmpty)
      try await wait("waiting to resume") { rpc.resume != nil && editor.string.isEmpty }
      rpc.emit("item/agentMessage/delta", ["itemId": "late", "delta": "old"])
      rpc.emit("turn/completed", ["turn": ["id": "t", "status": "completed"]])
      precondition(chat.running && chat.activeTurn.isEmpty && chat.workspaceDraft.text == phase)
      precondition(!undo.canUndo && !undo.canRedo)
      try await Task.sleep(for: .milliseconds(550))
      try await wait("slow resume placeholder") { promptCount() == 1 }
      precondition(chat.lines.count == 3000 && chat.pendingUser?.id == user.id)
      try await wait("stable local ID after landing") { feed.visibleIDs.contains("m/" + user.id) }
      let resume = rpc.resume!
      rpc.resume = nil
      if phase == "resume" {
        type("draft")
        editor.setMarkedText("xin", selectedRange: NSRange(location: 3, length: 0),
          replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
        resume.resume(throwing: Issue("resume rejected"))
        try await wait("rejected resume during composition") { !chat.running && chat.draft.hasPrefix("resume\n") }
        precondition(editor.hasMarkedText() && editor.string == "draftxin")
        editor.setMarkedText("新", selectedRange: NSRange(location: 1, length: 0),
          replacementRange: editor.markedRange())
        editor.finishComposition()
        precondition(editor.selectedRange().location == editor.string.utf16.count)
      } else {
        resume.resume()
        try await wait("one committed prompt") {
          rpc.start != nil && projected() && promptCount() == 1 && chat.lines.count == 3001
        }
        precondition(chat.lines.last?.text == phase && rpc.submitted.last == phase)
        precondition(chat.workspaceDraft.text.isEmpty && chat.workspaceDraft.photos.isEmpty)
        precondition(chat.promptID == user.id && chat.lines.last?.id == user.id)
        precondition(chat.promptReceipt?.local == user.id && chat.promptReceipt?.index == 3000)
        precondition(chat.promptReceipt?.base == originalRevision && chat.promptReceipt?.echo == nil)
        let start = rpc.start!
        rpc.start = nil
        if phase == "ok" { start.resume(); break }
        type("draft")
        start.resume(throwing: Issue("start rejected"))
      }
      try await wait("restore draft and remove failed prompt") {
        !chat.running && chat.lines.count == 3000 && promptCount() == 0 &&
          chat.draft == phase + (phase == "resume" ? "\ndraft新" : "\ndraft") && editor.string == chat.draft
      }
      print("PASS", phase, "failure restored both drafts, no ghost prompt")
    }
    try await wait("active turn") { chat.activeTurn == "t" }
    // Force a single projection even if SwiftUI happens to schedule the
    // on-screen view before both notifications have arrived.
    let batched = FeedScroll(chat, saved: nil)
    let state = Timeline(chat: chat, pending: nil, arriving: 0, phase: .working,
      jump: 0, footer: 88, follow: .constant(true))
    batched.update(state) { _ in }
    precondition(batched.projectedOffset(for: "landing") != nil)
    let question: JSON = ["item": ["id": "user", "type": "userMessage",
      "content": [["type": "text", "text": "ok"]]] as JSON]
    rpc.emit("item/started", question)
    let accepted = chat.revision
    rpc.emit("item/completed", question)
    precondition(chat.revision == accepted)
    precondition(chat.promptReceipt?.echo?.id == "t/user" && chat.promptReceipt?.echo?.revision == chat.revision)
    precondition(chat.promptID.isEmpty && chat.lines.last?.id == "t/user")
    rpc.emit("item/started", ["item": ["id": "live", "type": "agentMessage", "text": "开头"]])
    batched.update(state) { _ in }
    let reference = FeedScroll(chat, saved: nil)
    reference.update(state) { _ in }
    precondition(batched.batchedPrompts == 1 && batched.matchesProjection(reference))
    precondition(batched.renderedText(for: "t/live") == "开头")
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
