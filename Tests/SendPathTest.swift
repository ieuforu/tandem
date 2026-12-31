#if canImport(AppKit)
import SwiftUI
#else
import Foundation
#endif

// In-memory double. Sending is impossible outside this process, even on a failed assertion.
@MainActor final class RPC {
  var shared = false
  var experimentalSearch = false
  let supportsIncludedThreadIDs = true
  var images = false
  var connected = true
  var onEvent: ((String, JSON, Any?) -> Void)?
  var onUserMessage: ((String, JSON, WireUserMessage) -> Void)?
  var onLoss: ((String) -> Void)?
  typealias Reader = @MainActor (String, JSON) async throws -> JSON
  static var nextReader: Reader?
  static var nextShared = false
  static weak var lastConnected: RPC?
  var read: Reader?
  func connect(_ engine: Engine, cwd: String) async throws {
    guard let reader = Self.nextReader else { throw Issue("unexpected connect") }
    Self.nextReader = nil
    if Self.nextShared { shared = true; Self.nextShared = false }
    Self.lastConnected = self
    read = reader
    connected = true
  }
  static func waitForExit(of thread: String) async throws {}
  func close() { connected = false }
  var onSend: ((JSON) -> Void)?
  func send(_ payload: JSON) {
    guard let onSend else { preconditionFailure("unexpected notification") }
    onSend(payload)
  }
  var resume: CheckedContinuation<Void, Error>?
  var start: CheckedContinuation<Void, Error>?
  var submitted = [String]()
  var returnedStart = false
  var returnedID = "t"
  var resumeStatus = "idle"
  var interrupts = [String]()
  var duringPreparation: (() async -> Void)?
  var beforeQueueClaim: (() -> Void)?
  private var willClaimQueue = false
  private var withdrewQueue = false
  var holdWrite = false
  var pendingWrite: (@MainActor @Sendable () -> Void)?
  var hasUnwrittenPrompt: Bool { pendingWrite != nil }
  func completeWrite() {
    let callback = pendingWrite
    pendingWrite = nil
    callback?()
  }
  func withdrawQueuedPrompt() -> Bool {
    guard willClaimQueue else { return false }
    willClaimQueue = false
    withdrewQueue = true
    return true
  }
  func call(_ method: String, timeout: Int, prepare: @escaping @Sendable () -> JSON,
    willSend: () throws -> Void, didWrite: (@MainActor @Sendable () -> Void)? = nil,
    withdrawablePrompt: Bool = false) async throws -> JSON {
    let params = prepare()
    await duringPreparation?()
    try willSend()
    if withdrawablePrompt, let beforeQueueClaim {
      willClaimQueue = true
      withdrewQueue = false
      beforeQueueClaim()
      willClaimQueue = false
      if withdrewQueue { throw Issue("排队已暂停，消息未发送。") }
    }
    if let didWrite {
      pendingWrite = didWrite
      if !holdWrite { completeWrite() }
    }
    return try await call(method, params, timeout: timeout)
  }
  func call(_ method: String, _ params: JSON, timeout: Int = 45) async throws -> JSON {
    if let read { return try await read(method, params) }
    precondition(params.str("threadId") == "demo")
    switch method {
    case "thread/resume":
      try await withCheckedThrowingContinuation { resume = $0 }
      return ["thread": ["id": "demo", "status": ["type": resumeStatus]] as JSON]
    case "turn/start":
      submitted.append(params.rows("input").last?.str("text") ?? "")
      try await withCheckedThrowingContinuation { start = $0 }
      returnedStart = true
      return ["turn": ["id": returnedID, "status": "inProgress"]]
    case "turn/interrupt":
      interrupts.append(params.str("turnId"))
      return [:]
    default: preconditionFailure("unexpected RPC \(method)")
    }
  }
  func emit(_ method: String, _ params: JSON) {
    onEvent?(method, params.merging(["threadId": "demo", "turnId": "t"]) { _, v in v }, nil)
  }
}

@main struct SendPathTest {
  #if canImport(AppKit)
  @MainActor static func checkEditorEviction() async throws {
    let a = Chat(.codex, nil, "/tmp"), b = Chat(.codex, nil, "/tmp")
    defer { a.close(); b.close() }
    let body = String(repeating: "中文 👩🏾‍💻 e\u{301} 草稿\n", count: 750)
    a.draft = body
    b.draft = body
    let frame = NSRect(x: 0, y: 0, width: 320, height: 95)
    func mount(_ chat: Chat, zeroSize: Bool = false) -> HoverEditorScroll {
      let scroll = HoverEditorScroll(frame: zeroSize ? .zero : frame)
      let view = MessageView(frame: scroll.contentView.bounds)
      view.isRichText = false
      view.allowsUndo = true
      view.font = .systemFont(ofSize: 15)
      view.isVerticallyResizable = true
      view.autoresizingMask = [.width]
      view.textContainer?.widthTracksTextView = true
      scroll.documentView = view
      view.bindDraft(chat)
      return scroll
    }
    let range = NSRange(location: 95, length: 4)
    weak var old: MessageView?
    var y: CGFloat = 0
    let attachment = Attachment(data: Data([7]))
    do {
      let scroll = mount(a)
      let view = scroll.documentView as! MessageView
      old = view
      view.appendToDraft("末尾", photos: [attachment], in: a)
      try await waitFor("undo group") { view.undoManager?.groupingLevel == 0 }
      view.setSelectedRange(range)
      scroll.contentView.scroll(to: NSPoint(x: 0, y: 940))
      y = scroll.contentView.bounds.minY
      precondition(y > 0)
      Composer.dismantleNSView(scroll, coordinator: ())
    }
    try await waitFor("evicted editor released") { old == nil }
    let otherScroll = mount(b)
    let other = otherScroll.documentView as! MessageView
    precondition(!other.undoManager!.canUndo && other.selectedRange() != range)
    let scroll = mount(a, zeroSize: true)
    let view = scroll.documentView as! MessageView
    try await Task.sleep(for: .milliseconds(10))
    scroll.setFrameSize(frame.size)
    try await waitFor("long draft scroll") { abs(scroll.contentView.bounds.minY - y) < 1 }
    precondition(view.selectedRange() == range && view.string == body + "末尾")
    view.undoManager!.undo()
    precondition(view.string == body && a.draft == body && a.photos.isEmpty && b.draft == body)
    view.undoManager!.redo()
    precondition(a.draft == body + "末尾" && a.photos.first?.id == attachment.id)
    other.setMarkedText("周末", selectedRange: NSRange(location: 2, length: 0),
      replacementRange: NSRange(location: 0, length: 0))
    other.bindDraft(b)
    precondition(other.hasMarkedText())
    other.detachDraft()
    precondition(b.draft == "周末" + body)
    let caret = NSRange(location: 31, length: 0)
    view.setSelectedRange(caret)
    view.bindDraft(b)
    precondition(!view.hasMarkedText() && view.string == b.draft)
    view.bindDraft(a)
    precondition(view.selectedRange() == caret && view.undoManager!.canUndo)
    view.detachDraft()
    let previous = a.draft
    a.draft = ""
    a.draft = previous
    view.bindDraft(a)
    precondition(!view.undoManager!.canUndo && view.selectedRange() != caret)
    weak var released: Chat?
    weak var detachedUndo: UndoManager?
    do {
      let transient = Chat(.codex, nil, "/tmp")
      released = transient
      transient.draft = body
      view.bindDraft(transient)
      view.appendToDraft("临时", photos: [attachment], in: transient)
      try await waitFor("temporary undo group") { view.undoManager?.groupingLevel == 0 }
      detachedUndo = view.undoManager
      view.detachDraft()
      MessageView.trim([a.id, b.id, transient.id])
      precondition(detachedUndo?.canUndo == true)
      transient.close()
      MessageView.trim([a.id, b.id])
    }
    try await waitFor("closed chat and undo released") { released == nil && detachedUndo == nil }
    print("PASS eviction releases the view and restores scroll, selection, caret and grouped text/photo undo")
    print("PASS marked text stays with its chat, replaced drafts discard history even after a reset")
  }

  @MainActor static func checkComposerCommands() {
    let chat = Chat(.codex, nil, "/tmp")
    defer { chat.close() }
    chat.ready = true
    chat.choices = [Choice(id: "a", name: "a", supportsFast: true), Choice(id: "b", name: "b")]
    chat.selected = "a"
    let sender = ComposerSender(), editor = MessageView()
    editor.chat = chat
    sender.bind(editor, firstPhoto: nil)
    var sent = [String]()
    editor.send = { [weak chat] in sent.append(chat?.draft ?? "") }
    func enter(_ text: String) {
      chat.draft = text
      editor.syncDraft(text)
      sender.submit(chat)
    }
    enter("/")
    precondition(!chat.fastMode && chat.draft == "/")
    enter("/fast")
    precondition(chat.fastMode && editor.string.isEmpty && chat.draft.isEmpty)
    chat.running = true
    enter("/fast")
    precondition(chat.fastMode && chat.draft == "/fast")
    chat.activeTurn = "work"
    sender.enqueue(chat, after: "work")
    precondition(!chat.fastMode && chat.queuedMessages.isEmpty && chat.draft.isEmpty)
    chat.running = false
    chat.activeTurn = ""
    enter("/model")
    precondition(chat.draft == "/model ")
    enter("/model b")
    precondition(chat.selected == "b" && chat.draft.isEmpty)
    enter("/fast")
    precondition(!chat.fastMode && chat.draft == "/fast")
    enter("/compact")
    precondition(chat.draft == "/compact" && sent.isEmpty)
    for draft in ["/Users/me", "/fast/file", "输入 /fast", "/foo", "/model a\nb", "/compact\n"] {
      enter(draft)
      precondition(sent.last == draft)
    }
    print("PASS native command routing, busy guard, queue, ordinary paths and multiline input")
  }

  @MainActor static func checkManualCompaction() async throws {
    let chat = Chat(.codex, Session(id: "demo", title: "fixture", cwd: "/tmp"), "/tmp")
    let model = Model()
    chat.workspace = model
    model.chat = chat
    let rpc = chat.rpc
    defer { rpc.read = nil; model.pendingSave?.cancel(); chat.close() }
    rpc.shared = true
    chat.draft = "/compact"
    chat.ready = true
    chat.lastStatus = "completed"
    chat.contextUsed = 1
    chat.contextMax = 1000
    precondition(ContextCompaction.manualBlock(chat) != nil)
    chat.attached = true
    let other = Chat(.codex, nil, "/tmp")
    defer { other.close() }
    other.draft = "另一个会话"
    let edited = "  下一条草稿 e\u{301}\n"
    let rejected = "未能开始压缩，请检查 Codex 连接"
    for mode in ["precheckSwitch", "unchanged", "edited", "switched", "retyped", "existingError"] {
      model.chat = chat
      chat.error = ""
      chat.draft = "/compact"
      let sender = ComposerSender(), editor = MessageView()
      editor.bindDraft(chat)
      sender.bind(editor, firstPhoto: nil)
      let normal = sender.commands.detail(.compact, in: chat)
      var calls = [String]()
      rpc.read = { method, params in
        precondition(params.str("threadId") == "demo", mode)
        calls.append(method)
        if method == "thread/read" {
          if mode == "precheckSwitch" { model.chat = other }
          return ["thread": ["id": "demo", "status": ["type": "idle"]] as JSON]
        }
        precondition(method == "thread/compact/start" && chat.running && chat.draft.isEmpty, mode)
        switch mode {
        case "edited": chat.draft = edited
        case "switched":
          model.chat = other
          throw RPCTimeout(method: method)
        case "retyped": chat.draft = "/compact"
        case "existingError":
          chat.draft = edited
          chat.error = "连接已断开"
        default: break
        }
        throw Issue("unsupported")
      }
      sender.submit(chat)
      try await waitFor("compact: " + mode) {
        !calls.isEmpty && sender.commands.blocked(.compact, in: chat) == ContextCompaction.manualBlock(chat)
      }
      let switched = mode == "precheckSwitch" || mode == "switched"
      precondition(model.chat === (switched ? other : chat) && other.draft == "另一个会话" && other.error.isEmpty, mode)
      let expected = mode == "precheckSwitch" ? ["thread/read"] : ["thread/read", "thread/compact/start"]
      precondition(calls == expected && !chat.running && !chat.automaticCompaction && chat.lastStatus == "completed", mode)
      let draft = mode == "edited" || mode == "existingError" ? edited : "/compact"
      precondition(chat.draft.utf8.elementsEqual(draft.utf8), mode)
      switch mode {
      case "edited", "retyped": precondition(chat.error == rejected, mode)
      case "switched": precondition(chat.error == "压缩请求超时，请先检查会话状态", mode)
      case "existingError": precondition(chat.error == "连接已断开", mode)
      default: precondition(chat.error.isEmpty, mode)
      }
      // Keep the old editor mounted across the switch to catch stale or duplicate menu errors.
      precondition(editor.chat === chat, mode)
      model.chat = chat
      precondition(sender.commands.detail(.compact, in: chat) == (mode == "unchanged" ? rejected : normal), mode)
    }
    chat.error = ""
    for mode in ["phone", "edit", "switch", "rejected", "success"] {
      model.chat = chat
      chat.draft = "/compact"
      var calls = [String]()
      rpc.read = { method, params in
        precondition(params.str("threadId") == "demo")
        calls.append(method)
        if method == "thread/read" {
          precondition(chat.draft == "/compact")
          if mode == "edit" { chat.draft = "改主意了" }
          if mode == "switch" { model.chat = nil }
          let status = mode == "phone" ? "active" : "idle"
          return ["thread": ["id": "demo", "status": ["type": status]] as JSON]
        }
        precondition(method == "thread/compact/start" && chat.automaticCompaction && chat.draft.isEmpty)
        if mode == "rejected" { throw Issue("unsupported") }
        rpc.emit("turn/started", ["turn": ["id": "t", "status": "inProgress"]])
        return [:]
      }
      let reason = await ContextCompaction.manual(chat, draft: chat.draft)
      precondition((reason == nil) == (mode == "success"))
      if mode == "success" {
        precondition(chat.running && chat.automaticCompaction && chat.draft.isEmpty)
        chat.draft = "下一条草稿"
        rpc.emit("turn/completed", ["turn": ["id": "t", "status": "completed"]])
        precondition(chat.draft == "下一条草稿")
      } else {
        precondition(chat.draft == (mode == "edit" ? "改主意了" : "/compact"))
      }
      let expected = ["rejected", "success"].contains(mode) ? ["thread/read", "thread/compact/start"] : ["thread/read"]
      precondition(calls == expected && !chat.running && !chat.automaticCompaction && chat.lastStatus == "completed")
    }
    print("PASS manual compaction, phone handoff, draft edits, tab switch, rejection and completion")
  }
  #endif

  #if canImport(AppKit)
  @MainActor static func main() {
    if CommandLine.arguments.contains("--background") {
      checkBackgroundDeltas()
      return
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    // Synthetic text edits don't deliver a real AppKit event. Let the
    // private undo managers see event boundaries even on an idle Mac.
    let timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
      MainActor.assumeIsolated {
        if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero,
          modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
          subtype: 0, data1: 0, data2: 0) {
          NSApp.postEvent(event, atStart: false)
        }
      }
    }
    defer { timer.invalidate() }
    Task { @MainActor in
      do { try await run(); exit(0) } catch { print("FAIL", error.localizedDescription); exit(1) }
    }
    app.run()
  }
  #else
  @MainActor static func main() async throws { try await run() }
  #endif
  @MainActor static func waitFor(_ note: String, attempts: Int = 200, _ ready: () -> Bool) async throws {
    for _ in 0..<attempts where !ready() { try await Task.sleep(for: .milliseconds(5)) }
    guard ready() else { throw Issue("timeout: " + note) }
  }
  @MainActor static func checkFastMode() async throws {
    let chat = Chat(.codex, nil, "/tmp")
    defer { chat.close() }
    let models: [JSON] = [
      ["model": "a", "serviceTiers": [["id": "priority"]]],
      ["model": "b", "additionalSpeedTiers": ["fast"]],
      ["model": "c", "serviceTiers": [["id": "other"]], "additionalSpeedTiers": ["fast"]],
    ]
    var tiers = [String](), steers = 0
    RPC.nextReader = { method, params in
      precondition(params["serviceTier"] == nil)
      if method != "turn/start" { precondition(params["serviceTierForTurn"] == nil) }
      switch method {
      case "config/read": return ["config": ["model": "a"]]
      case "model/list": return ["data": models]
      case "thread/start": return ["thread": ["id": "demo", "model": "a"]]
      case "turn/start":
        tiers.append(params.str("serviceTierForTurn"))
        return ["turn": ["id": "t\(tiers.count)", "status": "inProgress"]]
      case "turn/steer":
        steers += 1
        return ["turnId": "t1"]
      default: preconditionFailure("unexpected RPC \(method)")
      }
    }
    chat.rpc.shared = true
    await chat.open()
    precondition(chat.choices.map(\.supportsFast) == [true, true, false])
    precondition(chat.overrides()["serviceTierForTurn"] == nil && chat.setFastMode(true) && chat.fastMode)
    for i in 1...3 {
      if i == 3 { precondition(chat.setFastMode(false) && !chat.fastMode) }
      chat.draft = "message \(i)"
      chat.submit()
      try await waitFor("local speed") { chat.activeTurn == "t\(i)" }
      if i == 1 {
        chat.draft = "more"
        chat.supplement()
        try await waitFor("untiered steer") { steers == 1 && !chat.awaitingSupplement }
      }
      if i == 2 {
        chat.draft = "queued"
        chat.enqueueDraft(after: "t2")
        guard let queued = chat.queuedMessages.first else { throw Issue("missing queued follow-up") }
        precondition(chat.setFastMode(false) && chat.queuePaused)
        precondition(chat.withdrawQueued(queued.id) == "queued")
      }
      chat.event("turn/completed", ["threadId": "demo", "turn": ["id": "t\(i)", "status": "completed"]], nil)
    }
    precondition(tiers == ["priority", "priority", "default"])
    precondition(chat.setFastMode(true))
    chat.event("thread/settings/updated", ["threadId": "demo", "threadSettings": ["model": "b"]], nil)
    precondition(!chat.fastMode && chat.selected == "b" && chat.overrides()["serviceTierForTurn"] == nil)
    chat.select("c")
    precondition(!chat.setFastMode(true) && chat.overrides()["serviceTierForTurn"] == nil)
    chat.select("b")
    precondition(chat.setFastMode(true))
    chat.select("a")
    precondition(!chat.fastMode && chat.setFastMode(true))
    chat.rpc.duringPreparation = { [weak chat] in chat?.choices = [] }
    chat.draft = "keep this"
    chat.submit()
    try await waitFor("lost speed capability") { !chat.running }
    precondition(tiers.count == 3 && chat.draft == "keep this" && !chat.fastMode)
    chat.choices = [Choice(id: "a", name: "a", supportsFast: true)]
    precondition(chat.setFastMode(true))
    chat.invalidateLogin()
    precondition(!chat.fastMode && !chat.setFastMode(true) && chat.overrides()["serviceTierForTurn"] == nil)
    print("PASS per-turn Fast, shared thread isolation, steer, queue, model and account changes")
  }
  #if canImport(AppKit)
  // Advance the production batch synchronously. No display, timer races,
  // network, account lookup or backing workspace file are needed.
  @MainActor static func checkBackgroundDeltas() {
    let model = Model()
    let tabs = (0..<8).map { i in
      let chat = Chat(.codex, Session(id: "s\(i)", title: "fixture", cwd: "/tmp"), "/tmp")
      chat.workspace = model
      chat.running = true
      chat.event("turn/started", ["threadId": chat.sessionID, "turn": ["id": "t"]], nil)
      chat.event("item/started", ["threadId": chat.sessionID, "turnId": "t",
        "item": ["type": "agentMessage", "id": "a", "text": ""]], nil)
      return chat
    }
    defer { tabs.forEach { $0.close() } }
    model.chat = tabs[0]
    var notices = Array(repeating: 0, count: tabs.count)
    let observers = tabs.enumerated().map { i, chat in
      chat.transcript.objectWillChange.sink { notices[i] += 1 }
    }
    defer { observers.forEach { $0.cancel() } }
    func append(_ chat: Chat, _ text: String) {
      chat.event("item/agentMessage/delta", ["threadId": chat.sessionID, "turnId": "t",
        "itemId": "a", "delta": text], nil)
    }
    for round in 0..<32 {
      for chat in tabs {
        for part in [chat.sessionID, "中文", "👩🏽", "\u{200D}💻", "e", "\u{301}", "\r", "\n"] {
          append(chat, part)
        }
      }
      model.backgroundDeltas.flush()
      precondition(tabs[0].revision == round + 1)
      tabs[0].flushText()
      precondition(tabs.allSatisfy { $0.revision == round + 2 })
    }
    for chat in tabs {
      let text = String(repeating: chat.sessionID + "中文👩🏽‍💻e\u{301}\r\n", count: 32)
      precondition(chat.lines.last?.text.utf8.elementsEqual(text.utf8) == true)
    }
    precondition(notices[0] == 32 && notices.dropFirst().allSatisfy { $0 == 0 })
    print("PASS 8 tabs, 2048 deltas, 32 foreground and 0 background transcript notifications")

    append(tabs[1], "切回")
    model.chat = tabs[1]
    precondition(notices[1] == 1 && tabs[1].lines.last!.text.hasSuffix("切回"))
    model.setWorkspaceSuspended(true)
    append(tabs[1], "隐藏")
    model.backgroundDeltas.flush()
    precondition(notices[1] == 1 && tabs[1].lines.last!.text.hasSuffix("隐藏"))
    append(tabs[1], "恢复")
    model.setWorkspaceSuspended(false)
    precondition(notices[1] == 2 && tabs[1].lines.last!.text.hasSuffix("隐藏恢复"))

    for i in 2...4 { append(tabs[i], "尾\(i)") }
    tabs[2].event("item/commandExecution/requestApproval",
      ["threadId": "s2", "turnId": "t", "command": "test"], 1)
    tabs[3].event("turn/completed", ["threadId": "s3", "turn": ["id": "t", "status": "completed"]], nil)
    tabs[4].rpc.onLoss?("lost connection")
    precondition(tabs[2].requests.count == 1 && !tabs[3].running && !tabs[4].running)
    for i in 2...4 { precondition(tabs[i].lines.last!.text.hasSuffix("尾\(i)")) }
    let revisions = tabs.map(\.revision)
    model.backgroundDeltas.flush()
    precondition(tabs.map(\.revision) == revisions)

    let tool = tabs[5]
    tool.event("item/started", ["threadId": "s5", "turnId": "t",
      "item": ["type": "commandExecution", "id": "cmd", "command": "test", "status": "inProgress"]], nil)
    var output = 0
    let inspector = tool.commandOutput.objectWillChange.sink { output += 1 }
    defer { inspector.cancel() }
    for text in ["一", "二"] {
      tool.event("item/commandExecution/outputDelta", ["threadId": "s5", "turnId": "t",
        "itemId": "cmd", "delta": text], nil)
      model.backgroundDeltas.flush()
    }
    precondition(notices[5] == 1 && output == 0 && tool.lines.last?.text == "test\n一二")
    model.chat = tool
    precondition(notices[5] == 2 && output == 1 && tool.transcript.value == tool.revision)
    print("PASS switching, suspension, approval, completion, disconnect and command catch-up")
  }

  @MainActor static func checkConnectionEvents() async throws {
    let model = Model()
    func tab(_ id: String) -> Chat {
      let c = Chat(.codex, Session(id: id, title: id, cwd: "/tmp"), "/tmp")
      c.ready = true
      c.attached = true
      c.rpc.shared = true
      model.tabs.append(c)
      return c
    }
    let selected = tab("selected"), active = tab("active"), idle = tab("idle"), local = tab("local")
    defer { for c in model.tabs { c.close() } }
    model.chat = selected
    local.rpc.shared = false
    local.running = true
    local.activeTurn = "private"
    active.event("turn/started", ["threadId": active.sessionID, "turn": ["id": "running"]], nil)
    precondition(active.running && local.running)
    var probes = 0, reads = 0
    active.rpc.read = { method, params in
      precondition(method == "thread/turns/list" && params.str("itemsView") == "notLoaded")
      probes += 1
      return ["page": HistoryPage([["id": "running", "status": "inProgress"]])]
    }
    for c in [local, idle] { c.rpc.read = { _, _ in preconditionFailure("unexpected tab refresh") } }
    selected.rpc.read = { method, _ in
      if method == "thread/turns/list" {
        reads += 1
        let item: JSON = ["type": "agentMessage", "id": "answer", "text": "done"]
        return ["page": HistoryPage([["id": "past", "status": "completed", "items": [item]]])]
      }
      precondition(method == "thread/read")
      return ["thread": ["id": "selected"]]
    }
    model.connectionChanged(.path(available: true))
    model.connectionChanged(.path(available: false))
    try await Task.sleep(for: .milliseconds(650))
    precondition(probes == 0 && reads == 0)
    model.setWorkspaceSuspended(true)
    model.connectionChanged(.wake)
    for _ in 0..<4 { model.connectionChanged(.path(available: true)) }
    try await waitFor("background shared turn") { probes == 1 }
    precondition(reads == 0 && active.running && local.running)
    model.setWorkspaceSuspended(false)
    try await waitFor("deferred visible tab") { reads == 1 }
    model.connectionChanged(.path(available: true))
    try await waitFor("route change without wake") { probes == 2 && reads == 2 }
    precondition(active.running && local.running)
    print("PASS initial/offline path, coalesced wake, running background turns and deferred idle refresh")
  }
  #endif
  @MainActor static func checkSharedArrival() async throws {
    let model = Model()
    let session = Session(id: "demo", title: "shared", cwd: "/tmp")
    let chat = Chat(.codex, session, "/tmp")
    let other = Chat(.codex, nil, "/tmp")
    chat.workspace = model
    model.chat = other
    let rpc = chat.rpc
    defer { rpc.read = nil; chat.close(); other.close() }
    rpc.shared = true
    func turn(_ id: String, item: String = "q") -> JSON {
      let prompt: JSON = ["type": "userMessage", "id": item, "content": [["type": "text", "text": id]]]
      return ["id": id, "status": "completed", "items": [prompt]]
    }
    @MainActor final class Snapshot { var turns = [JSON]() }
    let page = Snapshot()
    page.turns = [turn("old")]
    var calls = [String]()
    RPC.nextReader = { method, _ in
      calls.append(method)
      switch method {
      case "thread/resume":
        return ["thread": ["id": "demo"], "initialTurnsPage": ["data": Array(page.turns.reversed())]]
      case "model/list": return [:]
      case "thread/turns/list": return ["page": HistoryPage(page.turns)]
      case "thread/read": return ["thread": ["id": "demo"]]
      default: preconditionFailure("unexpected RPC \(method)")
      }
    }
    await chat.open()
    precondition(chat.ready && chat.sharedArrival == nil)
    chat.prepend(HistoryPage([turn("older")]))
    chat.event("turn/started", ["threadId": "elsewhere", "turn": ["id": "foreign"]], nil)
    chat.event("turn/started", ["threadId": "demo", "turn": ["id": "old"]], nil)
    precondition(!chat.running && chat.sharedArrival == nil)
    rpc.emit("turn/started", ["turn": ["id": "t"]])
    rpc.emit("item/started", ["item": ["type": "commandExecution", "id": "cmd"]])
    chat.event("item/started", ["threadId": "elsewhere", "turnId": "t", "item": turn("t").rows("items")[0]], nil)
    precondition(chat.sharedArrival == nil)
    let prompt = turn("t").rows("items")[0]
    rpc.emit("item/started", ["item": prompt])
    rpc.emit("item/completed", ["item": prompt])
    rpc.emit("item/agentMessage/delta", ["itemId": "reply", "delta": "new"])
    precondition(chat.sharedArrival == "t/q" && other.sharedArrival == nil)
    let backlog = String(repeating: "离开期间收到的回复👩🏽‍💻", count: 64)
    rpc.emit("item/agentMessage/delta", ["itemId": "reply", "delta": backlog])
    model.chat = chat
    chat.clearSharedArrival()
    rpc.emit("item/agentMessage/delta", ["itemId": "reply", "delta": " suffix"])
    rpc.emit("turn/completed", ["turn": ["id": "t", "status": "completed"]])
    precondition(chat.lines.last?.text == "new" + backlog + " suffix")
    precondition(chat.sharedArrival == nil && calls == ["thread/resume", "model/list"])
    // A refresh can renumber persisted items, or cover several missed turns.
    for (expected, snapshot) in [(nil, [turn("t", item: "renumbered")]),
        ("next/q", [turn("t"), turn("next"), turn("last")]), (nil, [turn("next"), turn("last")]),
        (nil, [turn("last"), turn("older")])] {
      page.turns = snapshot
      chat.reconcile(force: true)
      try await waitFor("shared arrival snapshot") { chat.link != .refreshing }
      precondition(chat.link == .normal && chat.sharedArrival == expected)
      chat.clearSharedArrival()
    }
    // Reopening a retired tab uses a descending resume snapshot, not a new read.
    chat.retireConnection()
    page.turns = [turn("older"), turn("afterResume")]
    RPC.nextReader = rpc.read
    await chat.open()
    precondition(chat.ready && chat.sharedArrival == "afterResume/q")
    precondition(calls.suffix(2) == ["thread/resume", "model/list"])
    // Later batches must not move the first unread item. A completed
    // rollout can assign a different ID to the same live prompt.
    page.turns = [turn("afterResume", item: "posted")]
    for suffix in ["one", "two"] {
      page.turns.append(turn(suffix))
      chat.reconcile(force: true)
      try await waitFor("shared arrival renumbering") { chat.link != .refreshing }
      guard chat.link == .normal, chat.sharedArrival == "afterResume/posted" else {
        throw Issue("Lost the first shared prompt across refreshes")
      }
    }
    var duplicate = turn("afterResume", item: "copy")
    duplicate["items"] = duplicate.rows("items") + turn("afterResume", item: "also-copy").rows("items")
    page.turns[0] = duplicate
    chat.reconcile(force: true)
    try await waitFor("ambiguous shared prompt") { chat.link != .refreshing }
    guard chat.sharedArrival == nil else { throw Issue("Guessed a renumbered prompt") }
    chat.event("turn/started", ["threadId": "demo", "turn": ["id": "live"]], nil)
    chat.event("item/started", ["threadId": "demo", "turnId": "live",
      "item": ["type": "agentMessage", "id": "r"]], nil)
    precondition(chat.sharedArrival == nil)
    chat.event("item/agentMessage/delta", ["threadId": "demo", "turnId": "live",
      "itemId": "r", "delta": "reply"], nil)
    precondition(chat.sharedArrival == "live/r")
    chat.invalidateLogin()
    precondition(chat.sharedArrival == nil)
    print("PASS shared arrival, inactive tab/window, replay, pagination, reconnect and account isolation")
    #if canImport(AppKit)
      try checkSharedReading()
    #endif
  }
  #if canImport(AppKit)
  @MainActor static func checkSharedReading() throws {
    let model = Model()
    model.storage = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("arrival.plist")
    let chat = Chat(.codex, Session(id: "demo", title: "shared", cwd: "/tmp"), "/tmp")
    chat.workspace = model
    model.chat = chat
    chat.ready = true
    chat.historyReady = true
    chat.attached = true
    chat.rpc.shared = true
    chat.draft = "保留输入"
    chat.lines = (0..<50).map { Line(id: "old\($0)/a", kind: .agent, text: "历史 \($0)") }
    // Provide native clip bounds and lifecycle callbacks without ordering
    // a window on screen. Model sends didReadChat when key focus returns.
    let frame = CGRect(x: 0, y: 0, width: 760, height: 530)
    let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
    let control = ReturnControl()
    let feed = FeedScroll(chat, saved: nil)
    window.contentView = feed
    defer { control.scroll?.detach(); chat.close() }
    func update(_ feed: FeedScroll) {
      feed.update(Timeline(chat: chat, pending: nil, arriving: nil, phase: .done,
        jump: 0, footer: 88, follow: .constant(true), returnControl: control)) { _ in }
    }
    func receive(_ turn: String) {
      func emit(_ method: String, _ payload: JSON) {
        chat.event(method, payload.merging(["threadId": "demo", "turnId": turn]) { _, v in v }, nil)
      }
      emit("turn/started", ["turn": ["id": turn]])
      emit("item/started", ["item": ["type": "userMessage", "id": "q", "content": []]])
      emit("item/completed", ["item": ["type": "userMessage", "id": "q",
        "content": [["type": "text", "text": turn]]]])
      emit("item/agentMessage/delta", ["itemId": "a", "delta": String(repeating: "回复\n", count: 20)])
      emit("turn/completed", ["turn": ["id": turn, "status": "completed"]])
    }
    update(feed)
    model.setWorkspaceSuspended(true)
    receive("bottom")
    model.didReadChat.send(chat)
    guard chat.sharedArrival == "bottom/q", feed.stamp != chat.revision else {
      throw Issue("Consumed a shared prompt before resuming")
    }
    model.setWorkspaceSuspended(false)
    model.didReadChat.send(chat)
    guard feed.reading == nil, abs(feed.y - feed.maximum) < 1, chat.sharedArrival == nil,
      feed.visibleIDs.contains("a/bottom/a/0") else { throw Issue("Did not resume following the latest reply") }

    feed.contentView.scroll(to: CGPoint(x: 0, y: feed.maximum - 1300))
    feed.reflectScrolledClipView(feed.contentView)
    guard let mark = feed.reading else { throw Issue("Missing reading position") }
    model.setWorkspaceSuspended(true)
    receive("first")
    receive("second")
    model.setWorkspaceSuspended(false)
    model.didReadChat.send(chat)
    feed.revealSharedArrival("second/q")
    guard chat.sharedArrival == "first/q", let after = feed.reading, after.id == mark.id,
      abs(after.offset - mark.offset) < 1 else { throw Issue("Reading moved while away") }
    feed.revealSharedArrival("first/q")
    guard chat.sharedArrival == nil, feed.visibleIDs.contains("m/first/q"), feed.y < feed.maximum - 100
    else { throw Issue("First unread jump skipped to the end") }

    feed.isHidden = true
    model.chat = nil
    receive("latest")
    feed.revealSharedArrival("latest/q")
    model.chat = chat
    feed.isHidden = false
    feed.resumeDisplay()
    model.didReadChat.send(chat)
    guard chat.sharedArrival == "latest/q", feed.returnToLatest(), chat.sharedArrival == nil,
      feed.visibleIDs.contains("a/latest/a/0"), abs(feed.y - feed.maximum) < 1
    else { throw Issue("Direct return failed to consume the marker") }
    // Merely switching apps leaves the feed attached and up to date.
    receive("inactive")
    model.didReadChat.send(chat)
    guard chat.sharedArrival != nil else { throw Issue("Consumed before projection") }
    update(feed)
    model.didReadChat.send(chat)
    guard chat.sharedArrival == nil, !window.isVisible, chat.draft == "保留输入" else {
      throw Issue("Stale marker after returning to a visible window")
    }
    // A remounted timeline shows the latest page while it is still looking
    // for an old bookmark. It must not mistake this for following the tail.
    feed.detach()
    chat.readingStore = model.readingStore
    model.readingStore.set(.init(row: "m/earlier/q", offset: 3), for: "Codex/demo")
    receive("duringRestore")
    chat.historyReady = false
    let restored = FeedScroll(chat, saved: nil)
    window.contentView = restored
    update(restored)
    model.didReadChat.send(chat)
    guard restored.reading == nil, chat.sharedArrival == "duringRestore/q" else {
      throw Issue("Pinned preview consumed the unread marker")
    }
    let prompt: JSON = ["id": "q", "type": "userMessage", "content": [["type": "text", "text": "早先"]]]
    chat.prepend(HistoryPage([["id": "earlier", "status": "completed", "items": [prompt]]]))
    chat.historyReady = true
    update(restored)
    model.didReadChat.send(chat)
    guard restored.reading?.id == "m/earlier/q", chat.sharedArrival == "duringRestore/q",
      !window.isVisible else { throw Issue("Arrival displaced the restored bookmark") }
    print("PASS shared tab follows latest or retains history, first unread, direct return, inactive window, pending restore")
  }
  #endif
  @MainActor static func checkSharedRejoin() async throws {
    let chat = Chat(.codex, Session(id: "demo", title: "shared", cwd: "/tmp"), "/tmp")
    defer { chat.close() }
    let old = chat.rpc
    old.shared = true
    chat.ready = true
    chat.attached = true
    old.emit("turn/started", ["turn": ["id": "t"]])
    chat.draft = "排队"
    chat.enqueueDraft(after: "t")
    let queued = chat.queuedMessages[0].id
    chat.draft = "输入中"
    var calls = [String](), resume: CheckedContinuation<Void, Never>?
    var probe: CheckedContinuation<Void, Never>?, returned = false
    old.read = { method, params in
      precondition(method == "thread/turns/list" && params.str("itemsView") == "notLoaded")
      await withCheckedContinuation { probe = $0 }
      returned = true
      return ["page": HistoryPage([["id": "t", "status": "completed"]])]
    }
    chat.recoverSharedConnection()
    try await waitFor("probe before shared connection loss") { probe != nil }
    RPC.nextShared = true
    RPC.nextReader = { method, params in
      calls.append(method)
      if method == "model/list" { return [:] }
      precondition(method == "thread/resume" && params.str("threadId") == "demo")
      await withCheckedContinuation { resume = $0 }
      let past: JSON = ["id": "t", "status": "completed", "items": [
        ["id": "a", "type": "agentMessage", "text": "已完成"]]]
      let live: JSON = ["id": "phone", "status": "inProgress", "items": [
        ["id": "a", "type": "agentMessage", "text": "手机"]]]
      return ["thread": ["id": "demo", "status": ["type": "active"]] as JSON,
        "initialTurnsPage": ["data": [live, past]]]
    }
    old.onLoss?("disconnected")
    for _ in 0..<3 { chat.recoverSharedConnection() }
    try await waitFor("automatic shared reconnect", attempts: 600) { resume != nil }
    let fresh = chat.rpc
    precondition(fresh !== old && !chat.ready && !chat.running && chat.queuePaused)
    let draft = " \t保留 e\u{301}\r\n"
    chat.draft = draft
    chat.submit()
    chat.retryReading()
    for _ in 0..<3 { chat.recoverSharedConnection() }
    let params: JSON = ["threadId": "demo", "turnId": "phone", "command": "review"]
    fresh.onEvent?("item/commandExecution/requestApproval", params, 1)
    fresh.onEvent?("item/agentMessage/delta", params.merging(["itemId": "a", "delta": "继续"]) { _, v in v }, nil)
    resume?.resume()
    try await waitFor("resume and buffered phone events") { chat.ready && !chat.changingConnection }
    probe?.resume()
    try await waitFor("late wake probe on previous socket") { returned }
    old.onLoss?("obsolete")
    old.onEvent?("serverRequest/resolved", ["threadId": "demo", "requestId": 1], nil)
    fresh.emit("turn/completed", ["turn": ["id": "t", "status": "completed"]])
    chat.flushText()
    precondition(chat.ready && chat.running && chat.activeTurn == "phone")
    precondition(chat.requests.map(\.detail) == ["review"] && chat.lines.map(\.text) == ["已完成", "手机继续"])
    precondition(calls == ["thread/resume", "model/list"] && chat.queuePaused && !chat.canConfirmQueued)
    precondition(chat.withdrawQueued(queued) == "排队" && chat.draft.utf8.elementsEqual(draft.utf8))
    fresh.onEvent?("serverRequest/resolved", ["threadId": "demo", "turnId": "phone", "requestId": 1], nil)
    precondition(chat.requests.isEmpty && chat.canQueue, "the previous completed turn must not block the phone turn")
    print("PASS shared reconnect isolates stale events, buffers new requests and preserves queued and edited drafts")
  }
  @MainActor static func checkUnconfirmedSharedSend() async throws {
    let chat = Chat(.codex, Session(id: "demo", title: "shared", cwd: "/tmp"), "/tmp")
    defer { chat.close() }
    let old = chat.rpc
    old.shared = true
    chat.ready = true
    chat.attached = true
    let a = Attachment(data: Data([1])), b = Attachment(data: Data([2]))
    chat.draft = "\t首次\r\n"
    chat.photos = [a]
    chat.submit()
    try await waitFor("shared send without receipt") { old.start != nil }
    chat.draft = "后写"
    chat.photos = [b]
    chat.recoverSharedConnection()
    await Task.yield()
    old.onLoss?("lost receipt")
    RPC.nextShared = true
    RPC.nextReader = { method, _ in
      if method == "model/list" { return [:] }
      precondition(method == "thread/resume")
      let item: JSON = ["id": "q", "type": "userMessage", "content": [["type": "text", "text": "首次"]]]
      let turn: JSON = ["id": "old", "status": "completed", "items": [item]]
      return ["thread": ["id": "demo"], "initialTurnsPage": ["data": [turn]]]
    }
    chat.retryReading()
    chat.recoverSharedConnection()
    chat.submit()
    try await waitFor("unconfirmed shared reconnect") { chat.ready && !chat.changingConnection }
    precondition(chat.lastStatus == "unknown" && chat.error.contains("没有自动重发"))
    precondition(chat.draft == "\t首次\r\n\n后写" && chat.photos.map(\.id) == [a.id, b.id])
    let fresh = chat.rpc
    fresh.read = nil
    chat.draft = "下一条"
    chat.submit()
    try await waitFor("one explicit successor") { fresh.start != nil }
    old.start?.resume()
    fresh.onEvent?("turn/completed", ["threadId": "demo", "turn": ["id": "old", "status": "completed"]], nil)
    try await waitFor("late receipt") { old.returnedStart }
    precondition(chat.running && chat.activeTurn.isEmpty)
    fresh.returnedID = "local"
    fresh.start?.resume()
    try await waitFor("correct owner of successor") { chat.activeTurn == "local" }
    precondition(old.submitted == ["首次"] && fresh.submitted == ["下一条"])
    print("PASS missing shared receipt keeps both drafts and images, late replies cannot claim a new send")
  }
  @MainActor static func checkSharedWake() async throws {
    enum Scenario: CaseIterable {
      case live, timeout, missing, completed, failed, changedThread, changedLogin, changedTurn
      case newPrompt, newApproval, question, wrongMetadata, unconfirmed, closed
    }
    for scenario in Scenario.allCases {
      let chat = Chat(.codex, Session(id: "demo", title: "shared", cwd: "/tmp"), "/tmp")
      defer { chat.close() }
      let rpc = chat.rpc
      rpc.shared = true
      chat.ready = true
      chat.attached = true
      rpc.emit("turn/started", ["turn": ["id": "t"]])
      rpc.emit("item/agentMessage/delta", ["itemId": "a", "delta": "开头"])
      let draft = "  保留 e\u{301}\r\n", photo = Attachment(data: Data([9]))
      var reads = [String](), writes = [String](), pending: CheckedContinuation<Void, Never>?
      var returned = false
      rpc.read = { method, params in
        precondition(params.str("threadId") == "demo")
        if method == "turn/start" {
          writes.append(params.rows("input")[0].str("text"))
          return ["turn": ["id": "next", "status": "inProgress"]]
        }
        if method == "thread/read" {
          reads.append(method)
          let id = scenario == .wrongMetadata ? "other" : "demo"
          return ["thread": ["id": id, "status": ["type": "idle"]] as JSON]
        }
        precondition(method == "thread/turns/list" && params.str("sortDirection") == "desc")
        let view = params.str("itemsView")
        reads.append(view)
        let status = scenario == .failed ? "failed" : "completed"
        if view == "notLoaded" {
          precondition(reads.count == 1)
          await withCheckedContinuation { pending = $0 }
          returned = true
          if scenario == .timeout { throw RPCTimeout(method: method) }
          return ["page": HistoryPage([["id": scenario == .missing ? "other" : "t",
            "status": scenario == .live ? "inProgress" : status]])]
        }
        let reply: JSON = ["id": "a", "type": "agentMessage", "text": "开头和结尾"]
        return ["page": HistoryPage([["id": "t", "status": scenario == .unconfirmed ? "inProgress" : status,
          "items": [reply], "error": ["message": "fixture"]]])]
      }
      for _ in 0..<4 { chat.recoverSharedConnection() }
      try await waitFor("single shared wake probe") { pending != nil }
      switch scenario {
      case .changedThread: chat.sessionID = "another"
      case .changedLogin: chat.invalidateLogin()
      case .changedTurn, .newPrompt:
        rpc.emit("turn/completed", ["turn": ["id": "t", "status": "completed"]])
        if scenario == .changedTurn {
          chat.event("turn/started", ["threadId": "demo", "turn": ["id": "next"]], nil)
        } else {
          chat.draft = "发送一次"
          chat.submit()
          try await waitFor("next prompt") { chat.activeTurn == "next" }
        }
      case .newApproval:
        chat.event("item/commandExecution/requestApproval", ["threadId": "demo", "turnId": "t", "command": "review"], 1)
      case .question:
        chat.event("item/tool/requestUserInput", ["threadId": "demo", "turnId": "t", "questions": [
          ["id": "q", "header": "问题", "question": "说明", "options": NSNull()] as JSON]], 1)
        chat.requests[0].form?.answers["q"] = .text("只保留在问题中")
      case .closed: chat.close()
      default: break
      }
      chat.draft = draft
      chat.photos = [photo]
      chat.recoverSharedConnection()
      pending?.resume()
      try await waitFor("shared probe return") { returned }
      await Task.yield()
      let terminal = scenario == .completed || scenario == .failed
      let full = terminal || scenario == .wrongMetadata || scenario == .unconfirmed
      precondition(reads == (full ? ["notLoaded", "full", "thread/read"] : ["notLoaded"]))
      precondition(writes == (scenario == .newPrompt ? ["发送一次"] : []))
      precondition(chat.draft.utf8.elementsEqual(draft.utf8) && chat.photos.map(\.id) == [photo.id])
      if scenario == .closed { continue }
      precondition(chat.rpc === rpc && rpc.connected && chat.ready && chat.link == .normal)
      if terminal {
        precondition(!chat.running && chat.lines.map(\.text) == ["开头和结尾"] && chat.completionTimes["t"] == nil)
        precondition(chat.lastStatus == (scenario == .failed ? "failed" : "completed"))
        precondition(chat.error == (scenario == .failed ? "fixture" : ""))
      } else {
        let next = scenario == .changedTurn || scenario == .newPrompt
        precondition(chat.running && chat.activeTurn == (next ? "next" : "t"))
        precondition(chat.lines.first?.text == "开头")
        if scenario == .newApproval { precondition(chat.requests.map(\.detail) == ["review"]) }
        if scenario == .question { precondition(chat.requests.first?.form?.result != nil) }
      }
    }
    print("PASS repeated shared wake probes, missed completions, draft and request isolation, late reads and new prompts")
  }
  @MainActor static func checkMessageQueue() async throws {
    enum Scenario: CaseIterable {
      case success, failed, stopped, lost, unscoped, login, thread, shared, newMode
      case rejected, lostReceipt, cancelPreparation, switchDuringPreparation, modelChangedBack
    }
    for scenario in Scenario.allCases {
      let chat = Chat(.codex, Session(id: "demo", title: "fixture", cwd: "/tmp"), "/tmp")
      let rpc = chat.rpc
      defer { chat.close() }
      chat.ready = true
      chat.attached = true
      var writes = [String]()
      rpc.read = { method, params in
        if method == "turn/interrupt" { return [:] }
        precondition(method == "turn/start" && params.str("threadId") == "demo")
        let payload = params.rows("input")
        precondition(payload.count == 1 && payload[0].str("type") == "text")
        writes.append(payload[0].str("text"))
        if writes.count == 2 {
          if scenario == .rejected { throw Issue("rejected") }
          if scenario == .lostReceipt { throw RPCTimeout(method: "turn/start") }
        }
        return ["turn": ["id": "t\(writes.count)", "status": "inProgress"]]
      }
      func finish(_ id: String, status: String = "completed") {
        chat.event("turn/completed", ["threadId": "demo", "turn": ["id": id, "status": status]], nil)
      }
      let blank = "\t \r\n\u{00a0}\u{2003}\u{3000}"
      chat.draft = blank
      precondition(!chat.canSend)
      chat.draft = "initial"
      precondition(chat.canSend)
      chat.submit()
      try await waitFor("queue initial") { chat.activeTurn == "t1" }
      chat.draft = blank
      precondition(!chat.canQueue && !chat.canSupplement)
      chat.draft += "👩🏽‍💻"
      precondition(chat.canQueue && chat.canSupplement)
      let first = "\t检查 e\u{301}\r\n", next = "继续", later = "不要发送"
      chat.draft = first
      chat.automaticCompaction = true
      precondition(!chat.canQueue)
      chat.automaticCompaction = false
      chat.enqueueDraft(after: "old")
      precondition(chat.canQueue && chat.queuedMessages.isEmpty)
      chat.enqueueDraft(after: "t1")
      precondition(chat.hasDraft && chat.draft.isEmpty)
      for _ in 1..<Chat.queueLimit {
        chat.draft = next
        chat.enqueueDraft(after: "t1")
      }
      chat.draft = later
      chat.enqueueDraft(after: "t1")
      precondition(chat.queuedMessages.count == Chat.queueLimit && chat.draft == later)
      for item in chat.queuedMessages.dropFirst(2) {
        precondition(chat.withdrawQueued(item.id) == next && chat.withdrawQueued(item.id) == nil)
      }
      let photo = Attachment(data: Data([5]))
      chat.photos = [photo]
      precondition(!chat.canQueue)
      let snapshot = first + "\n" + next + "\n" + later
      precondition(chat.workspaceDraft.text.utf8.elementsEqual(snapshot.utf8))
      finish("wrong")
      precondition(chat.running && writes == ["initial"])
      switch scenario {
      case .failed: finish("t1", status: "failed")
      case .lost: rpc.onLoss?("offline")
      case .unscoped: finish("")
      case .stopped: chat.stop(); finish("t1")
      case .login: chat.invalidateLogin(); finish("t1")
      case .thread: chat.sessionID = "other"; chat.sessionID = "demo"; finish("t1")
      case .shared: rpc.shared = true; finish("t1")
      case .newMode: chat.mode = .fullAccess; finish("t1")
      case .modelChangedBack: chat.select("other"); chat.select(""); finish("t1")
      case .cancelPreparation, .switchDuringPreparation:
        rpc.duringPreparation = { [weak chat] in
          if scenario == .cancelPreparation { chat?.stop() }
          else { chat?.pauseQueue() }
        }
        finish("t1")
      case .rejected, .lostReceipt: finish("t1")
      case .success:
        finish("t1")
        finish("t1")
        precondition(chat.workspaceDraft.text.utf8.elementsEqual(snapshot.utf8))
        try await waitFor("first queued prompt") { chat.activeTurn == "t2" }
        finish("t1")
        precondition(chat.activeTurn == "t2" && writes.count == 2)
        finish("t2")
        try await waitFor("second queued prompt") { chat.activeTurn == "t3" }
        finish("t3")
      }
      try await waitFor("queue settled \(scenario)") { !chat.running }
      precondition(chat.draft == later && chat.photos.first?.id == photo.id)
      let trimmed = first.trimmingCharacters(in: .whitespacesAndNewlines)
      if scenario == .success {
        precondition(writes == ["initial", trimmed, next] && chat.queuedMessages.isEmpty)
        precondition(chat.workspaceDraft.text == later && !chat.queuePaused)
      } else {
        precondition(chat.queuePaused && chat.queuedMessages.count == 2, "\(scenario)")
        precondition(chat.workspaceDraft.text.utf8.elementsEqual(snapshot.utf8))
        precondition(writes == ([.rejected, .lostReceipt].contains(scenario)
          ? ["initial", trimmed] : ["initial"]), "\(scenario)")
      }
    }
    print("PASS queued prompts in order, duplicate completions, ownership, cancellation and failed writes")
  }
  @MainActor static func checkPrivateQueueReceipt() async throws {
    enum Scenario: CaseIterable { case unscopedCompletion, lostAfterUnscoped, missingID, retiredID, observed }
    for scenario in Scenario.allCases {
      let chat = Chat(.codex, Session(id: "demo", title: "private", cwd: "/tmp"), "/tmp")
      let rpc = chat.rpc
      defer { chat.close() }
      chat.ready = true
      chat.attached = true
      let queued = "\t检查 e\u{301}\r\n"
      var writes = [String](), receipt: CheckedContinuation<JSON, Error>?, receiptReturned = false
      rpc.read = { method, params in
        precondition(method == "turn/start")
        writes.append(params.rows("input")[0].str("text"))
        if writes.count == 1 { return ["turn": ["id": "old", "status": "inProgress"]] }
        defer { receiptReturned = true }
        return try await withCheckedThrowingContinuation { receipt = $0 }
      }
      func event(_ method: String, _ id: String) {
        chat.event(method, ["threadId": "demo", "turn": ["id": id, "status": "completed"]], nil)
      }
      chat.draft = "first"
      chat.submit()
      try await waitFor("initial private turn") { chat.activeTurn == "old" }
      chat.draft = queued
      chat.enqueueDraft(after: "old")
      chat.draft = "later"
      event("turn/completed", "old")
      try await waitFor("write before private receipt") { receipt != nil }
      precondition(!rpc.hasUnwrittenPrompt && chat.workspaceDraft.text.utf8.elementsEqual((queued + "\nlater").utf8))
      event("turn/completed", "")
      precondition(chat.running && chat.activeTurn.isEmpty, "Unscoped completion cleared the pending queue entry")
      if scenario == .observed { event("turn/started", "new") }
      if scenario == .lostAfterUnscoped { rpc.onLoss?("offline") }
      let id = scenario == .retiredID ? "old" : scenario == .unscopedCompletion ? "new" : ""
      if scenario == .missingID {
        rpc.onEvent?("item/started", ["threadId": "demo", "item": [
          "id": "unscoped", "type": "userMessage", "content": [["type": "text", "text": "other"]],
        ]], nil)
        precondition(chat.lines.last?.text == queued.trimmingCharacters(in: .whitespacesAndNewlines))
      }
      receipt?.resume(returning: ["turn": ["id": id, "status": scenario == .observed ? "completed" : "inProgress"]])
      let accepted = scenario == .unscopedCompletion || scenario == .observed
      try await waitFor("private receipt settled") {
        receiptReturned && (accepted ? chat.activeTurn == "new" : !chat.running)
      }
      precondition(writes == ["first", queued.trimmingCharacters(in: .whitespacesAndNewlines)])
      if accepted {
        event("turn/completed", "new")
        precondition(chat.lastStatus == "completed" && chat.workspaceDraft.text == "later" && !chat.queuePaused)
      } else {
        precondition(chat.lastStatus == "unknown" && chat.queuePaused && chat.queuedMessages.count == 1)
        precondition(chat.workspaceDraft.text.utf8.elementsEqual((queued + "\nlater").utf8))
        precondition(chat.lines.map(\.text) == ["first"])
      }
    }
    print("PASS private queue needs a scoped receipt and preserves exact text after an uncertain write")
  }
  @MainActor static func checkQueueAfterObservedStart(_ root: String) async throws {
    enum Outcome: CaseIterable { case timeout, rejected, closed }
    for outcome in Outcome.allCases {
      let chat = Chat(.codex, Session(id: "demo", title: "private", cwd: "/tmp"), "/tmp")
      let rpc = chat.rpc
      defer { chat.close() }
      #if canImport(AppKit)
        let model = Model()
        model.storage = URL(fileURLWithPath: root).appendingPathComponent("late-queue-\(outcome).plist")
        model.register(chat)
        model.chat = chat
        chat.changed = nil
        var file = WorkspaceFile(model.storage)
        defer { model.pendingSave?.cancel() }
      #endif
      chat.ready = true
      chat.attached = true
      var writes = [String](), receipt: CheckedContinuation<JSON, Error>?, receiptReturned = false
      rpc.read = { method, params in
        precondition(method == "turn/start")
        writes.append(params.rows("input")[0].str("text"))
        if writes.count == 2 {
          defer { receiptReturned = true }
          return try await withCheckedThrowingContinuation { receipt = $0 }
        }
        return ["turn": ["id": "t\(writes.count)", "status": "inProgress"]]
      }
      func event(_ method: String, _ id: String) {
        rpc.onEvent?(method, ["threadId": "demo", "turn": [
          "id": id, "status": method == "turn/completed" ? "completed" : "inProgress",
        ]], nil)
      }
      chat.draft = "first"
      chat.submit()
      try await waitFor("first private turn") { chat.activeTurn == "t1" }
      for text in ["second", "third"] {
        chat.draft = text
        chat.enqueueDraft(after: "t1")
      }
      event("turn/completed", "t1")
      try await waitFor("write pending receipt") { receipt != nil }
      #if canImport(AppKit)
        if outcome == .timeout {
          try await waitFor("save queued write without a turn ID") { model.pendingSave == nil }
          precondition(file.read().first?.restoredDraft == "second\nthird")
        }
      #endif
      event("turn/started", "t2")
      precondition(chat.activeTurn == "t2" && chat.workspaceDraft.text == "third")
      #if canImport(AppKit)
        if outcome == .timeout {
          precondition(model.pendingSave != nil)
          try await waitFor("save queue after a scoped start") { model.pendingSave == nil }
          precondition(file.read().first?.restoredDraft == "third")
        }
      #endif
      if outcome == .closed { rpc.close() }
      let failure: Error = outcome == .rejected ? Issue("late rejection") : RPCTimeout(method: "turn/start")
      receipt?.resume(throwing: failure)
      try await waitFor("late private receipt settled") { receiptReturned }
      if outcome == .closed {
        precondition(!chat.running && !chat.ready && chat.lastStatus == "unknown")
        precondition(chat.queuePaused && chat.workspaceDraft.text == "third" && writes == ["first", "second"])
      } else {
        precondition(chat.running && chat.ready && chat.activeTurn == "t2" && rpc.connected,
          "Late reply closed the live connection after a scoped start")
        event("turn/completed", "t2")
        try await waitFor("next queued turn after confirmed completion") { chat.activeTurn == "t3" }
        event("turn/completed", "t3")
        precondition(writes == ["first", "second", "third"] && !chat.running && chat.lastStatus == "completed")
        precondition(chat.queuedMessages.isEmpty && chat.workspaceDraft.text.isEmpty)
      }
    }
    print("PASS private queue follows a confirmed start after a late reply error on a live connection")
  }
  @MainActor static func checkSharedQueue() async throws {
    enum Scenario: CaseIterable {
      case idle, active, missing, mismatch, moved, noDirectory, raced, cancelled, withdrawn
      case accountChanged, directoryChanged, phoneCompleted, busyDuringRead, busyBeforeWrite, effortChanged
      case busyBeforeClaim, phoneBeforeClaim, effortBeforeClaim
      case itemDuringRead, itemBeforeClaim, unrelatedBeforeClaim
    }
    for scenario in Scenario.allCases {
      let chat = Chat(.codex, Session(id: "demo", title: "shared", cwd: "/tmp"), "/tmp")
      let rpc = chat.rpc
      defer { chat.close() }
      chat.ready = true
      chat.attached = true
      chat.effort = "high"
      rpc.shared = true
      var writes = 0, read: CheckedContinuation<Void, Never>?
      rpc.read = { method, params in
        precondition(params.str("threadId") == "demo")
        if method == "thread/read" {
          await withCheckedContinuation { read = $0 }
          if scenario == .missing { throw Issue("offline") }
          return ["thread": ["id": scenario == .mismatch ? "other" : "demo",
            "cwd": scenario == .moved ? "/other" : scenario == .noDirectory ? "" : "/tmp",
            "status": ["type": scenario == .active ? "active" : "idle"]] as JSON]
        }
        precondition(method == "turn/start" && params.rows("input").first?.str("text") == "first")
        writes += 1
        return ["turn": ["id": "local", "status": "inProgress"]]
      }
      chat.event("turn/started", ["threadId": "demo", "turn": ["id": "phone"]], nil)
      for text in ["first", "second"] {
        chat.draft = text
        chat.enqueueDraft(after: "phone")
      }
      let id = chat.queuedMessages[0].id
      precondition(!chat.canConfirmQueued)
      chat.event("turn/completed", ["threadId": "demo", "turn": ["id": "phone", "status": "completed"]], nil)
      await Task.yield()
      precondition(writes == 0 && chat.canConfirmQueued && read == nil)
      if scenario == .effortChanged {
        // Selecting the same level explicitly changes the outgoing override.
        chat.setEffort("high")
        precondition(chat.queuePaused && !chat.canConfirmQueued)
        precondition(chat.workspaceDraft.text == "first\nsecond")
        continue
      }
      let confirming = Task { await chat.confirmQueued(id) }
      try await waitFor("read shared state") { read != nil }
      // Another click during the read must not issue a second request.
      precondition(!chat.canConfirmQueued)
      await chat.confirmQueued(id)
      if scenario == .cancelled { confirming.cancel() }
      if scenario == .withdrawn { chat.withdrawQueued(id) }
      if scenario == .accountChanged { chat.event("account/updated", ["reason": "login"], nil) }
      if scenario == .directoryChanged {
        for path in ["/other", "/tmp"] {
          chat.event("thread/settings/updated", ["threadId": "demo", "threadSettings": ["cwd": path]], nil)
        }
      }
      if scenario == .phoneCompleted {
        chat.event("turn/started", ["threadId": "demo", "turn": ["id": "next"]], nil)
        chat.event("turn/completed", ["threadId": "demo", "turn": ["id": "next", "status": "completed"]], nil)
      }
      if scenario == .busyDuringRead {
        chat.event("thread/status/changed", ["threadId": "demo", "status": ["type": "active"]], nil)
      }
      if scenario == .itemDuringRead {
        chat.event("item/started", ["threadId": "demo", "turnId": "new-phone", "item": ["id": "i"]], nil)
      }
      if scenario == .raced {
        rpc.duringPreparation = { [weak chat] in
          chat?.event("turn/started", ["threadId": "demo", "turn": ["id": "new-phone"]], nil)
        }
      }
      if scenario == .busyBeforeWrite {
        rpc.duringPreparation = { [weak chat] in
          chat?.event("thread/status/changed", ["threadId": "demo", "status": ["type": "active"]], nil)
        }
      }
      if [.busyBeforeClaim, .phoneBeforeClaim, .effortBeforeClaim, .itemBeforeClaim, .unrelatedBeforeClaim].contains(scenario) {
        rpc.beforeQueueClaim = { [weak chat] in
          switch scenario {
          case .phoneBeforeClaim:
            chat?.event("turn/started", ["threadId": "demo", "turn": ["id": "new-phone"]], nil)
          case .itemBeforeClaim:
            chat?.event("item/started", ["threadId": "demo", "turnId": "new-phone", "item": ["id": "i"]], nil)
            precondition(chat?.queuePaused == true && chat?.activeTurn.isEmpty == true)
            chat?.event("turn/started", ["threadId": "demo", "turn": ["id": "new-phone"]], nil)
          case .unrelatedBeforeClaim:
            chat?.event("turn/started", ["threadId": "demo", "turnId": "a", "turn": ["id": "b"]], nil)
            chat?.event("item/started", ["threadId": "demo", "turnId": "phone", "item": ["id": "i"]], nil)
            chat?.event("item/started", ["threadId": "other", "turnId": "new-phone", "item": ["id": "i"]], nil)
          case .effortBeforeClaim: chat?.setEffort("medium")
          default:
            chat?.event("thread/status/changed", ["threadId": "demo", "status": ["type": "active"]], nil)
          }
        }
      }
      read?.resume()
      await confirming.value
      if scenario == .idle || scenario == .unrelatedBeforeClaim {
        try await waitFor("one manual send") { chat.activeTurn == "local" }
        chat.event("turn/completed", ["threadId": "demo", "turn": ["id": "local", "status": "completed"]], nil)
        await Task.yield()
        precondition(writes == 1 && chat.canConfirmQueued && chat.workspaceDraft.text == "second")
      } else if scenario == .withdrawn {
        precondition(writes == 0 && chat.canConfirmQueued && chat.workspaceDraft.text == "second")
      } else {
        if [.raced, .phoneBeforeClaim, .itemBeforeClaim].contains(scenario) {
          try await waitFor("remote handoff") { chat.activeTurn == "new-phone" }
        }
        if [.busyBeforeWrite, .busyBeforeClaim, .effortBeforeClaim].contains(scenario) {
          try await waitFor("shared stale idle read") { !chat.running }
        }
        precondition(writes == 0 && chat.queuePaused && chat.workspaceDraft.text == "first\nsecond")
      }
    }
    print("PASS shared queue requires confirmation per message and pauses on uncertain or changed remote state")
  }
  @MainActor static func checkQueueProject(_ root: String) async throws {
    enum Scenario: CaseIterable {
      case unchanged, beforeEnqueue, replaced, missing, downgraded, replacedBeforeWrite, downgradedBeforeWrite
    }
    let fs = FileManager.default, prefs = UserDefaults.standard
    for shared in [false, true] {
      for scenario in Scenario.allCases {
        let path = root + "/project-" + UUID().uuidString
        try fs.createDirectory(atPath: path, withIntermediateDirectories: true)
        let chat = Chat(.codex, Session(id: "demo", title: "project", cwd: path), path)
        let key = ProjectMode.key(path)!
        var keys = [key, key + ".demo"]
        defer {
          chat.close()
          for name in keys { prefs.removeObject(forKey: name) }
        }
        prefs.set(CodexMode.readOnly.rawValue, forKey: key)
        prefs.set(CodexMode.fullAccess.rawValue, forKey: key + ".demo")
        chat.mode = ProjectMode.saved(key, session: "demo")
        precondition(chat.mode == .fullAccess)
        func replaceDirectory() throws {
          try fs.moveItem(atPath: path, toPath: path + "-old")
          if scenario == .missing { return }
          try fs.createDirectory(atPath: path, withIntermediateDirectories: true)
          let replacement = ProjectMode.key(path)!
          precondition(replacement != key)
          // Even a replacement with equal permissions is a different target.
          prefs.set(CodexMode.fullAccess.rawValue, forKey: replacement)
          keys.append(replacement)
        }
        chat.ready = true
        chat.attached = true
        chat.rpc.shared = shared
        var writes = [String]()
        chat.rpc.read = { method, params in
          if method == "thread/read" {
            return ["thread": ["id": "demo", "cwd": path, "status": ["type": "idle"]] as JSON]
          }
          precondition(method == "turn/start" && params.obj("sandboxPolicy").str("type") == "dangerFullAccess")
          writes.append(params.rows("input")[0].str("text"))
          return ["turn": ["id": "t\(writes.count)", "status": "inProgress"]]
        }
        chat.draft = "initial"
        chat.submit()
        try await waitFor("project start") { chat.activeTurn == "t1" }
        if scenario == .beforeEnqueue { try replaceDirectory() }
        chat.draft = "queued"
        chat.enqueueDraft(after: "t1")
        precondition(chat.queuePaused == (scenario == .beforeEnqueue))
        chat.draft = "later"
        if scenario == .missing || scenario == .replaced { try replaceDirectory() }
        if scenario == .downgraded { prefs.removeObject(forKey: key + ".demo") }
        chat.rpc.duringPreparation = {
          if scenario == .replacedBeforeWrite { try! replaceDirectory() }
          if scenario == .downgradedBeforeWrite { prefs.removeObject(forKey: key + ".demo") }
        }
        chat.event("turn/completed", ["threadId": "demo", "turn": ["id": "t1", "status": "completed"]], nil)
        if shared && chat.canConfirmQueued { await chat.confirmQueued(chat.queuedMessages[0].id) }
        try await waitFor("project checks") { chat.activeTurn == "t2" || !chat.running }
        if scenario == .unchanged {
          precondition(writes == ["initial", "queued"] && chat.workspaceDraft.text == "later")
        } else {
          precondition(writes == ["initial"] && chat.queuePaused && chat.workspaceDraft.text == "queued\nlater")
        }
      }
    }
    print("PASS private and shared queues recheck directory identity and effective access before writing")
  }
  @MainActor static func checkSharedQueueReceipt() async throws {
    enum Scenario: CaseIterable { case accepted, rejected, completed, timeout, missingID, differentID, stop }
    for scenario in Scenario.allCases {
      let chat = Chat(.codex, Session(id: "demo", title: "shared", cwd: "/tmp"), "/tmp")
      defer { chat.close() }
      chat.ready = true
      chat.attached = true
      chat.rpc.shared = true
      var start: CheckedContinuation<JSON, Error>?, interrupts = [String]()
      chat.rpc.read = { method, params in
        if method == "thread/read" {
          return ["thread": ["id": "demo", "cwd": "/tmp", "status": ["type": "idle"]] as JSON]
        }
        if method == "turn/interrupt" { interrupts.append(params.str("turnId")); return [:] }
        precondition(method == "turn/start")
        return try await withCheckedThrowingContinuation { start = $0 }
      }
      func event(_ method: String, _ turn: String) {
        chat.event(method, ["threadId": "demo", "turn": ["id": turn, "status": "completed"]], nil)
      }
      event("turn/started", "old")
      chat.draft = "mac"
      chat.enqueueDraft(after: "old")
      chat.draft = "later"
      event("turn/completed", "old")
      await chat.confirmQueued(chat.queuedMessages[0].id)
      try await waitFor("shared write") { start != nil }
      let early = scenario == .accepted ? "local" : "phone"
      event("turn/started", early)
      chat.event("item/agentMessage/delta", ["threadId": "demo", "turnId": early,
        "itemId": "reply", "delta": early], nil)
      if scenario == .completed || scenario == .accepted { event("turn/completed", early) }
      if scenario == .stop { chat.stop(); await Task.yield() }
      precondition(chat.activeTurn.isEmpty && chat.workspaceDraft.text == "mac\nlater" && interrupts.isEmpty)
      switch scenario {
      case .rejected, .completed, .stop: start?.resume(throwing: Issue("occupied"))
      case .timeout: start?.resume(throwing: RPCTimeout(method: "turn/start"))
      default:
        start?.resume(returning: ["turn": ["id": scenario == .missingID ? "" : "local", "status": "inProgress"]])
      }
      try await waitFor("settle shared start") { !chat.running || !chat.activeTurn.isEmpty }
      switch scenario {
      case .accepted, .differentID:
        precondition(chat.workspaceDraft.text == "later" && chat.queuedMessages.isEmpty)
        if scenario == .accepted { precondition(chat.lastStatus == "completed" && chat.lines.last?.text == "local") }
        else { precondition(chat.activeTurn == "local" && chat.lines.count == 1) }
      default:
        precondition(chat.workspaceDraft.text == "mac\nlater" && chat.queuePaused)
        precondition(!chat.lines.contains { $0.text == "mac" } && interrupts.isEmpty)
        if scenario == .completed { precondition(chat.lastStatus == "completed" && chat.lines.last?.text == "phone") }
        if scenario == .rejected || scenario == .stop { precondition(chat.activeTurn == "phone" && !chat.stopping) }
        if scenario == .timeout || scenario == .missingID { precondition(chat.lastStatus == "unknown" && !chat.ready) }
      }
    }
    print("PASS shared receipt owns queued text, early deltas, phone rejection, timeout and interrupt isolation")
  }
  @MainActor static func checkSupplements() async throws {
    func fixture() -> Chat {
      let chat = Chat(.codex, Session(id: "demo", title: "fixture", cwd: "/tmp"), "/tmp")
      chat.ready = true
      chat.attached = true
      chat.running = true
      chat.activeTurn = "t"
      chat.draft = "\t补充 e\u{301}\r\n"
      return chat
    }
    do {
      let chat = fixture(), text = chat.draft, photo = Attachment(data: Data([1]))
      defer { chat.close() }
      chat.photos = [photo]
      chat.enqueueImageImport {}
      precondition(!chat.canSupplement)
      chat.cancelImageImports()
      chat.choices = [Choice(id: "text", name: "text", acceptsImages: false)]
      chat.select("text")
      precondition(!chat.canSupplement)
      chat.supplement()
      precondition(!chat.awaitingSupplement && chat.draft == text && chat.photos.map(\.id) == [photo.id])
      chat.photos = []
      precondition(chat.canSupplement)
    }
    for accepted in [false, true] {
      let chat = fixture(), photo = Attachment(data: Data([1])), next = Attachment(data: Data([2]))
      defer { chat.close() }
      chat.draft = ""
      chat.photos = [photo]
      var reply: CheckedContinuation<Void, Error>?
      chat.rpc.read = { method, params in
        precondition(method == "turn/steer" && params.str("threadId") == "demo" && params.str("expectedTurnId") == "t")
        let input = params.rows("input")
        precondition(input.count == 1 && input[0].str("type") == "image")
        precondition(input[0].str("url") == "data:image/png;base64,AQ==")
        try await withCheckedThrowingContinuation { reply = $0 }
        return ["turnId": "t"]
      }
      precondition(chat.canSupplement && !chat.canQueue)
      chat.supplement()
      precondition(chat.photos.isEmpty && chat.hasDraft && chat.workspaceDraft.photos.map(\.id) == [photo.id])
      chat.photos = [next]
      chat.supplement()
      precondition(!chat.canSupplement && chat.photos.map(\.id) == [next.id])
      try await waitFor("image steer") { reply != nil }
      precondition(chat.workspaceDraft.text.isEmpty && chat.workspaceDraft.photos.map(\.id) == [photo.id, next.id])
      if accepted { reply?.resume() } else { reply?.resume(throwing: Issue("rejected")) }
      try await waitFor("image receipt") { !chat.awaitingSupplement }
      let ids = accepted ? [next.id] : [photo.id, next.id]
      precondition(chat.draft.isEmpty && chat.photos.map(\.id) == ids && chat.workspaceDraft.photos.map(\.id) == ids)
      precondition(chat.running && chat.canSupplement && chat.supplementNotice.isEmpty == accepted)
      chat.photos = []
      precondition(chat.supplementNotice.isEmpty && !chat.hasDraft)
    }
    enum Outcome: CaseIterable { case stop, lost, unsupported, wrongID, acceptedLate, rejectFirst, rejectLast }
    for outcome in Outcome.allCases {
      let chat = fixture(), first = chat.draft, rpc = chat.rpc
      defer { chat.close() }
      let original = [Attachment(data: Data([1])), Attachment(data: Data([2]))]
      let next = Attachment(data: Data([5]))
      chat.photos = original
      var replies = [String: CheckedContinuation<String, Error>]()
      var sent = [String](), preparing: CheckedContinuation<Void, Never>?
      if outcome == .stop || outcome == .unsupported {
        rpc.duringPreparation = { await withCheckedContinuation { preparing = $0 } }
      }
      rpc.read = { method, params in
        if method == "turn/interrupt" { return [:] }
        precondition(method == "turn/steer" && params.str("threadId") == "demo")
        let id = params.str("expectedTurnId")
        let input = params.rows("input"), photos = id == "t" ? original : [next]
        precondition(input.map { $0.str("type") } == photos.map { _ in "image" } + ["text"])
        precondition(input.dropLast().map { $0.str("url") } == photos.map { $0.input(codex: true).str("url") })
        let text = input.last?.str("text") ?? ""
        precondition(!sent.contains(id) && text.utf8.elementsEqual((id == "t" ? first : "next").utf8))
        sent.append(id)
        let reply: String = try await withCheckedThrowingContinuation { replies[id] = $0 }
        return ["turnId": reply]
      }
      chat.supplement()
      try await waitFor("steer") { replies["t"] != nil || preparing != nil }
      precondition(chat.draft.isEmpty && chat.photos.isEmpty && chat.hasDraft && chat.awaitingSupplement)
      #if canImport(AppKit)
        // Discarding an inactive timeline must not reset in-flight ownership.
        Timeline.trim([])
      #endif
      chat.draft = "next"
      chat.photos = [next]
      chat.supplement()
      precondition(chat.draft == "next" && chat.photos.map(\.id) == [next.id] && !chat.canSupplement)
      var expectedPhotos = original + [next]
      precondition(chat.workspaceDraft.text.utf8.elementsEqual((first + "\nnext").utf8))
      precondition(chat.workspaceDraft.photos.map(\.id) == expectedPhotos.map(\.id))
      var expected = first + "\nnext"
      switch outcome {
      case .stop:
        chat.stop()
        preparing?.resume()
      case .unsupported:
        chat.choices = [Choice(id: chat.selected, name: "text", acceptsImages: false)]
        preparing?.resume()
      case .lost:
        rpc.onLoss?("offline")
        replies["t"]?.resume(throwing: CancellationError())
      case .wrongID:
        replies["t"]?.resume(returning: "other")
      case .acceptedLate, .rejectFirst, .rejectLast:
        rpc.emit("turn/completed", ["turn": ["id": "t", "status": "completed"]])
        precondition(!chat.running && chat.awaitingSupplement)
        if outcome == .acceptedLate {
          expected = "next"
          expectedPhotos = [next]
          replies["t"]?.resume(returning: "t")
        } else {
          chat.running = true
          chat.activeTurn = "new"
          chat.error = "new warning"
          precondition(chat.canSupplement)
          chat.supplement()
          try await waitFor("next steer") { replies["new"] != nil }
          chat.draft = "third"
          let third = Attachment(data: next.data)
          chat.photos = [third]
          expectedPhotos.append(third)
          expected += "\nthird"
          precondition(chat.workspaceDraft.text.utf8.elementsEqual(expected.utf8))
          precondition(chat.workspaceDraft.photos.map(\.id) == expectedPhotos.map(\.id))
          let order = outcome == .rejectFirst ? ["t", "new"] : ["new", "t"]
          replies[order[0]]?.resume(throwing: Issue("late rejection"))
          await Task.yield()
          replies[order[1]]?.resume(throwing: RPCTimeout(method: "turn/steer"))
        }
      }
      try await waitFor("settle supplements") { !chat.awaitingSupplement }
      precondition(chat.draft.utf8.elementsEqual(expected.utf8) && chat.photos.map(\.id) == expectedPhotos.map(\.id))
      precondition(chat.supplementNotice.isEmpty == (outcome == .acceptedLate))
      switch outcome {
      case .stop: precondition(sent.isEmpty && chat.stopping)
      case .unsupported: precondition(sent.isEmpty && chat.running && !chat.canSupplement)
      case .lost: precondition(chat.lastStatus == "unknown" && chat.error.contains("offline"))
      case .acceptedLate: precondition(chat.lastStatus == "completed" && chat.error.isEmpty)
      case .wrongID: precondition(sent == ["t"] && chat.error.isEmpty && chat.running)
      case .rejectFirst, .rejectLast:
        precondition(sent == ["t", "new"] && chat.error == "new warning" && chat.activeTurn == "new")
      }
    }
    print("PASS image-only and mixed steers, capability checks, snapshots and ordered attachment recovery")
    func echo(_ rpc: RPC, _ id: String, _ text: String, photo: Attachment? = nil, late: Bool = false) {
      var body: [JSON] = text.isEmpty ? [] : [["type": "text", "text": text]]
      var item: JSON = ["type": "userMessage", "id": id, "content": body]
      if let photo {
        body.insert(photo.input(codex: true), at: 0)
        if !late { item["content"] = body }
      }
      rpc.emit("item/started", ["item": item])
      item["content"] = body
      rpc.emit("item/completed", ["item": item])
      rpc.emit("item/completed", ["item": item])
    }
    // A supplement can echo before both its receipt and the question.
    // Neither matching text nor identical image bytes alone identify the prompt.
    let image = Attachment(data: Data([1])), other = Attachment(data: Data([2]))
    let pairs: [(String, Attachment?, String, Attachment)] = [
      ("base", nil, "base", other), ("base", image, "base", other),
      ("", image, "", other), ("base", image, "", Attachment(data: image.data)),
    ]
    for (question, original, text, extra) in pairs {
      let chat = fixture(), rpc = chat.rpc
      defer { chat.close() }
      chat.running = false
      chat.activeTurn = ""
      chat.draft = question
      if let original { chat.photos = [original] }
      rpc.read = { [unowned rpc] method, _ in
        if method == "turn/start" { return ["turn": ["id": "t", "status": "inProgress"]] }
        precondition(method == "turn/steer")
        echo(rpc, "extra", text, photo: extra, late: original != nil && !text.isEmpty)
        return ["turnId": "t"]
      }
      chat.submit()
      try await waitFor("initial question") { chat.activeTurn == "t" && !chat.promptID.isEmpty }
      let local = chat.promptID
      chat.draft = text
      chat.photos = [extra]
      chat.supplement()
      try await waitFor("early image echo") { !chat.awaitingSupplement }
      precondition(chat.promptID == local && chat.lines.map(\.id) == [local, "t/extra"])
      echo(rpc, "q", question, photo: original)
      rpc.emit("turn/completed", ["turn": ["id": "t", "status": "completed"]])
      precondition(chat.promptReceipt?.echo?.id == "t/q" && chat.lines.map(\.id) == ["t/q", "t/extra"])
      precondition(chat.lines.map(\.text) == [question, text])
      precondition(chat.lines[0].photos.map(\.id) == (original.map { [$0.id] } ?? []))
      precondition(chat.lines[1].photos.map(\.data) == [extra.data])
    }
    enum Echo: CaseIterable {
      case additional, delayedOriginal, sameOnly, sameThenPhoto, photoOnCompletion, sameNoPhoto
      case rejectBeforeFinish, rejectAfterFinish
    }
    for order in Echo.allCases {
      let chat = fixture(), rpc = chat.rpc
      defer { chat.close() }
      chat.running = false
      chat.activeTurn = ""
      chat.draft = "  base\r\n"
      let photo = Attachment(data: Data([1]))
      if order != .sameNoPhoto { chat.photos = [photo] }
      let different = order == .additional || order == .delayedOriginal
      let rejected = order == .rejectBeforeFinish || order == .rejectAfterFinish
      let extra = different ? "additional" : "base"
      let raw = order == .sameThenPhoto ? "  base\r\n" : extra
      var reject: CheckedContinuation<Void, Error>?
      rpc.read = { method, params in
        if method == "turn/start" { return ["turn": ["id": "t", "status": "inProgress"]] }
        precondition(method == "turn/steer")
        precondition(params.rows("input").first?.str("text") == raw)
        if rejected { try await withCheckedThrowingContinuation { reject = $0 } }
        return ["turnId": "t"]
      }
      chat.submit()
      try await waitFor("initial prompt") { chat.activeTurn == "t" && !chat.promptID.isEmpty }
      chat.draft = raw
      chat.supplement()
      try await waitFor("steer receipt") { !chat.awaitingSupplement || reject != nil }
      if order == .sameNoPhoto || rejected { echo(rpc, "q", "base") }
      if order == .photoOnCompletion { echo(rpc, "q", "base", photo: photo, late: true) }
      if !rejected { echo(rpc, "extra", extra) }
      if order == .delayedOriginal || order == .sameThenPhoto {
        echo(rpc, "q", "base", photo: order == .sameThenPhoto ? photo : nil)
      }
      if order == .rejectBeforeFinish {
        reject?.resume(throwing: Issue("rejected"))
        try await waitFor("rejected steer before completion") { !chat.awaitingSupplement }
      }
      rpc.emit("turn/completed", ["turn": ["id": "t", "status": "completed"]])
      if order == .rejectAfterFinish {
        reject?.resume(throwing: Issue("rejected"))
        try await waitFor("rejected steer after completion") { !chat.awaitingSupplement }
      }
      let first = order == .additional || order == .sameOnly ? "t/pending" : "t/q"
      precondition(chat.promptReceipt?.echo?.id == first && chat.draft == (rejected ? raw : ""))
      precondition(chat.lines.map(\.text) == (rejected ? ["base"] : ["base", extra]))
      precondition(chat.lines.map(\.id) == (rejected ? [first] : [first, "t/extra"]))
      precondition(chat.lines[0].photos.map(\.data) == (order == .sameNoPhoto ? [] : [photo.data]))
      precondition(chat.lines.dropFirst().allSatisfy { $0.photos.isEmpty })
      if different { precondition(chat.lines[0].photos.first?.id == photo.id) }
    }
    // A wire echo has no local UUIDs. Keep distinct equal attachments in
    // position, including when a start and a completion repeat the same item.
    for missingMiddle in [false, true] {
      let chat = fixture(), rpc = chat.rpc
      defer { chat.close() }
      chat.running = false
      chat.activeTurn = ""
      chat.draft = "base"
      let originals = [1, 2, 1].map { Attachment(data: Data([UInt8($0)])) }
      chat.photos = originals
      let content = chat.payload(chat.draft, originals)
      rpc.read = { method, _ in
        precondition(method == "turn/start")
        return ["turn": ["id": "t", "status": "inProgress"]]
      }
      chat.submit()
      try await waitFor("prompt with equal photos") { chat.activeTurn == "t" && !chat.promptID.isEmpty }
      let before = chat.revision
      for event in ["item/started", "item/started", "item/completed"] {
        var echo = content
        if missingMiddle && event == "item/completed" { echo[1]["url"] = "data:image/png;base64," }
        rpc.emit(event, ["item": ["type": "userMessage", "id": "q", "content": echo]])
        precondition(chat.lines[0].text == "base")
        precondition(chat.lines[0].photos.map(\.id) == originals.map(\.id))
        precondition(chat.lines[0].id == "t/q" && chat.revision == before + 1)
      }
    }
    // A duplicate ID cannot identify which original supplied an empty slot.
    do {
      let chat = fixture()
      defer { chat.close() }
      let a = Attachment(data: Data([1])), b = Attachment(data: Data([2]))
      chat.lines = [Line(id: "t/q", kind: .user, text: "base", photos: [a, a]),
        Line(id: "t/q", kind: .user, text: "base", photos: [a, b])]
      let echo = chat.payload("base", [a, Attachment(data: Data())])
      chat.rpc.emit("item/completed", ["item": ["type": "userMessage", "id": "q", "content": echo]])
      precondition(chat.lines[1].photos.map(\.data) == [a.data, Data()])
    }
    // Only a timeout still in the writer queue proves that the single
    // matching echo is the question. A partially written request can arrive.
    for (unsent, finishedFirst) in [(true, false), (true, true), (false, false), (false, true)] {
      let chat = fixture(), rpc = chat.rpc
      defer { chat.close() }
      chat.running = false
      chat.activeTurn = ""
      chat.draft = "base"
      let photo = Attachment(data: Data([9]))
      chat.photos = [photo]
      var reply: CheckedContinuation<Void, Error>?
      rpc.read = { method, _ in
        if method == "turn/start" { return ["turn": ["id": "t", "status": "inProgress"]] }
        precondition(method == "turn/steer")
        try await withCheckedThrowingContinuation { reply = $0 }
        return ["turnId": "t"]
      }
      chat.submit()
      try await waitFor("initial prompt") { chat.activeTurn == "t" && !chat.promptID.isEmpty }
      chat.draft = " base\r\n"
      chat.supplement()
      try await waitFor("steer write") { reply != nil }
      chat.draft = "\tnext"
      func finish() {
        echo(rpc, "q", "base")
        rpc.emit("turn/completed", ["turn": ["id": "t", "status": "completed"]])
      }
      if finishedFirst { finish() }
      reply?.resume(throwing: RPCTimeout(method: "turn/steer", unsent: unsent))
      try await waitFor("steer timeout") { !chat.awaitingSupplement }
      if !finishedFirst { finish() }
      let expected = unsent ? ["t/q"] : ["t/pending", "t/q"]
      precondition(chat.lines.map(\.id) == expected && chat.promptReceipt?.echo?.id == expected.first)
      precondition(chat.lines.flatMap(\.photos).map(\.id) == [photo.id] && !chat.lines[0].photos.isEmpty)
      precondition(chat.draft.utf8.elementsEqual(" base\r\n\n\tnext".utf8) && !chat.supplementNotice.isEmpty)
    }
    enum Batch: CaseIterable { case missing, lateImage, partial, rejectLast, rejectDuringImage }
    for order in Batch.allCases {
      let chat = fixture(), rpc = chat.rpc
      defer { chat.close() }
      chat.running = false
      chat.activeTurn = ""
      chat.draft = "base"
      let photo = Attachment(data: Data([7]))
      if order != .partial { chat.photos = [photo] }
      let rejected = order == .rejectLast || order == .rejectDuringImage
      var count = 0
      rpc.read = { [weak rpc] method, _ in
        if method == "turn/start" { return ["turn": ["id": "t", "status": "inProgress"]] }
        precondition(method == "turn/steer")
        count += 1
        if count == 3 && rejected {
          if order == .rejectDuringImage {
            rpc?.emit("item/started", ["item": ["id": "q", "type": "userMessage",
              "content": [["type": "text", "text": "base"]]]])
          }
          throw Issue("rejected")
        }
        return ["turnId": "t"]
      }
      chat.submit()
      try await waitFor("initial prompt") { chat.activeTurn == "t" && !chat.promptID.isEmpty }
      for (id, text) in [("z", "other"), ("a", "base"), ("m", "base")] {
        chat.draft = text
        chat.supplement()
        try await waitFor("batch steer") { !chat.awaitingSupplement }
        if (order == .partial && id == "z") || (rejected && id == "m") { continue }
        echo(rpc, id, text)
      }
      if order == .lateImage || order == .rejectDuringImage {
        echo(rpc, "q", "base", photo: photo, late: true)
      }
      if order == .partial { echo(rpc, "q", "base") }
      rpc.emit("turn/completed", ["turn": ["id": "t", "status": "completed"]])
      let expected: [String]
      switch order {
      case .missing: expected = ["t/pending", "t/z", "t/a", "t/m"]
      case .lateImage: expected = ["t/q", "t/z", "t/a", "t/m"]
      case .partial: expected = ["t/a", "t/m", "t/q"]
      case .rejectLast: expected = ["t/pending", "t/z", "t/a"]
      case .rejectDuringImage: expected = ["t/q", "t/z", "t/a"]
      }
      precondition(chat.lines.map(\.id) == expected && chat.promptReceipt?.echo?.id == expected.first)
      precondition(count == 3 && chat.lines.first?.text == "base" && chat.draft == (rejected ? "base" : ""))
      precondition(chat.lines[0].photos.map(\.data) == (order == .partial ? [] : [photo.data]))
      precondition(chat.lines.dropFirst().allSatisfy { $0.photos.isEmpty })
    }
    print("PASS supplements across stop, disconnect, delayed replies and out-of-order echoes")
  }
  @MainActor static func checkSupplementDuringResume() async throws {
    enum Outcome: CaseIterable { case stop, reject, begin }
    for outcome in Outcome.allCases {
      let chat = Chat(.codex, Session(id: "demo", title: "fixture", cwd: "/tmp"), "/tmp")
      defer { chat.close() }
      let earlier = "  A e\u{301}\r\n", question = "  B 🗒️\n", next = "\tC"
      let a = Attachment(data: Data([1])), b = Attachment(data: Data([2])), c = Attachment(data: Data([3]))
      chat.ready = true
      chat.running = true
      chat.activeTurn = "t"
      chat.draft = earlier
      chat.photos = [a]
      var steer: CheckedContinuation<Void, Error>?, resume: CheckedContinuation<Void, Never>?
      chat.rpc.read = { method, params in
        switch method {
        case "turn/steer":
          try await withCheckedThrowingContinuation { steer = $0 }
          return ["turnId": "t"]
        case "thread/resume":
          await withCheckedContinuation { resume = $0 }
          return ["thread": ["id": "demo"]]
        case "turn/start":
          precondition(outcome != .stop && params.rows("input").last?.str("text") == "B 🗒️")
          if outcome == .reject { throw Issue("new rejection") }
          return ["turn": ["id": "new", "status": "inProgress"]]
        default: preconditionFailure("unexpected call")
        }
      }
      chat.supplement()
      try await waitFor("outstanding supplement") { steer != nil }
      chat.rpc.emit("turn/completed", ["turn": ["id": "t", "status": "completed"]])
      chat.draft = question
      chat.photos = [b]
      chat.submit()
      try await waitFor("second resume") { resume != nil }
      chat.draft = next
      chat.photos = [c]
      steer?.resume(throwing: Issue("earlier rejection"))
      try await waitFor("earlier reply") { !chat.awaitingSupplement }
      let all = [earlier, question, next].joined(separator: "\n")
      precondition(chat.workspaceDraft.text.utf8.elementsEqual(all.utf8))
      precondition(chat.workspaceDraft.photos.map(\.id) == [a.id, b.id, c.id])
      if outcome == .stop { chat.stop() }
      resume?.resume()
      try await waitFor("new result") { !chat.running || chat.activeTurn == "new" }
      let expected = outcome == .begin ? earlier + "\n" + next : all
      precondition(chat.draft.utf8.elementsEqual(expected.utf8) && !chat.supplementNotice.isEmpty)
      precondition(chat.photos.map(\.id) == (outcome == .begin ? [a.id, c.id] : [a.id, b.id, c.id]))
      if outcome == .reject { precondition(chat.error == "new rejection") }
    }
    print("PASS old supplement and newer pending question retain order on cancel, rejection and start")
  }
  @MainActor static func checkPromptPreparation() async throws {
    enum Change: CaseIterable { case stop, permissions, proceed }
    for change in Change.allCases {
      let chat = Chat(.codex, Session(id: "demo", title: "fixture", cwd: "/tmp"), "/tmp")
      defer { chat.close() }
      let rpc = chat.rpc, first = Attachment(data: Data([255, 252, 33]))
      let next = Attachment(data: Data([64]))
      chat.ready = true
      chat.attached = true
      chat.mode = .workspace
      chat.select("picked", preferred: "high")
      chat.photos = [first]
      chat.draft = "  图片/\n🙂\r\n"
      let original = chat.draft
      var waiting: CheckedContinuation<Void, Never>?, sent = 0, resumed = false
      rpc.duringPreparation = {
        await withCheckedContinuation { waiting = $0 }
        resumed = true
      }
      rpc.read = { method, params in
        precondition(method == "turn/start" && params.str("threadId") == "demo")
        precondition(params.str("model") == "picked" && params.str("effort") == "high")
        precondition(params.obj("sandboxPolicy").str("type") == "workspaceWrite")
        let inputs = params.rows("input")
        precondition(inputs.count == 2 && inputs[0].str("url") == first.input(codex: true).str("url"))
        precondition(inputs[1].str("text") == "图片/\n🙂")
        sent += 1
        return ["turn": ["id": "t", "status": "completed"]]
      }
      chat.submit()
      try await waitFor("preparing prompt") { waiting != nil }
      chat.draft = "next"
      chat.photos = [next]
      let restored = original + "\nnext"
      precondition(chat.promptID.isEmpty && chat.lines.isEmpty && chat.running)
      precondition(chat.workspaceDraft.text.utf8.elementsEqual(restored.utf8))
      precondition(chat.workspaceDraft.photos.map(\.id) == [first.id, next.id])
      switch change {
      case .stop: chat.stop()
      case .permissions: chat.mode = .readOnly
      case .proceed: chat.select("next")
      }
      waiting?.resume()
      try await waitFor("prompt completion") { resumed && !chat.running }
      if change == .proceed {
        precondition(sent == 1 && chat.lastStatus == "completed" && chat.draft == "next")
        precondition(chat.photos.map(\.id) == [next.id] && chat.lines.count == 1)
      } else {
        precondition(sent == 0 && chat.lines.isEmpty && chat.draft.utf8.elementsEqual(restored.utf8))
        precondition(chat.photos.map(\.id) == [first.id, next.id])
        if change == .permissions { precondition(chat.error.contains("访问模式")) }
      }
    }
    print("PASS pending image autosave, stop during encoding, changed permissions and submission snapshot")
  }
  @MainActor static func checkCancelledModelChange() async throws {
    for key in ["", "model"] {
      let chat = Chat(.agy, Session(id: "demo", title: "fixture", cwd: "/tmp"), "/tmp")
      defer { chat.close() }
      chat.ready = true
      chat.agyConfigKey = key
      chat.appliedModel = "old"
      chat.select("new")
      chat.draft = "question"
      var models = [String](), prompts = [String]()
      var waiting: CheckedContinuation<Void, Never>?
      var server = "old"
      chat.rpc.read = { method, params in
        precondition(params.str("sessionId") == "demo")
        if method == "session/prompt" {
          prompts.append(server)
          return ["stopReason": "end_turn"]
        }
        precondition(method == (key.isEmpty ? "session/set_model" : "session/set_config_option"))
        precondition(params.str("configId") == key)
        server = params.str(key.isEmpty ? "modelId" : "value")
        models.append(server)
        await withCheckedContinuation { waiting = $0 }
        return [:]
      }
      chat.submit()
      try await waitFor("changing model") { waiting != nil }
      chat.stop()
      chat.select("old")
      waiting?.resume()
      waiting = nil
      precondition(!chat.running && chat.draft == "question" && chat.appliedModel.isEmpty)
      chat.submit()
      chat.select("between")
      try await waitFor("restoring model") { waiting != nil }
      chat.select("next")
      waiting?.resume()
      try await waitFor("restored model prompt") { !chat.running }
      precondition(models == ["new", "old"] && prompts == ["old"])
      precondition(chat.selected == "next" && chat.appliedModel == "old")
    }
    print("PASS cancelled ACP model changes, submit snapshot and later selection")
  }
  @MainActor static func checkStopOrder() async throws {
    func fixture() -> Chat {
      let chat = Chat(.codex, Session(id: "demo", title: "fixture", cwd: "/tmp"), "/tmp")
      chat.ready = true
      chat.draft = "  command\r\n"
      return chat
    }
    do {
      let chat = fixture(), text = chat.draft
      defer { chat.close() }
      chat.submit()
      chat.stop()
      precondition(!chat.running && chat.draft.utf8.elementsEqual(text.utf8))
      chat.submit()
      try await waitFor("resume") { chat.rpc.resume != nil }
      chat.draft = "next"
      chat.stop()
      precondition(!chat.running && chat.draft.utf8.elementsEqual((text + "\nnext").utf8))
      chat.rpc.resume?.resume()
      try await Task.sleep(for: .milliseconds(20))
      precondition(chat.rpc.submitted.isEmpty && chat.rpc.interrupts.isEmpty)
    }

    enum Order: CaseIterable { case stopFirst, startedFirst, deltaFirst, replyOnly, noID, finished, lost }
    for order in Order.allCases {
      let chat = fixture(), rpc = chat.rpc
      defer { chat.close() }
      chat.attached = true
      chat.submit()
      try await waitFor("start") { rpc.start != nil }
      let turn: JSON = ["turn": ["id": "t", "status": "inProgress"]]
      if order == .startedFirst { rpc.emit("turn/started", turn) }
      chat.stop()
      chat.stop()
      if order == .deltaFirst {
        rpc.emit("item/agentMessage/delta", ["itemId": "i", "delta": "a"])
      } else if order != .replyOnly && order != .noID {
        rpc.emit("turn/started", turn)
      }
      let done: JSON = ["turn": ["id": "t", "status": "interrupted"]]
      if order == .finished { rpc.emit("turn/completed", done) }
      if order == .lost { rpc.onLoss?("fixture") }
      if order == .noID { rpc.returnedID = "" }
      if [.stopFirst, .startedFirst, .deltaFirst].contains(order) {
        try await waitFor("early interrupt") { !rpc.interrupts.isEmpty }
        precondition(chat.running && chat.stopping && rpc.interrupts == ["t"])
      }
      rpc.start?.resume()
      try await waitFor("start reply") { rpc.returnedStart }
      if order == .noID {
        precondition(rpc.interrupts.isEmpty)
        rpc.emit("turn/started", turn)
      }
      if order != .finished && order != .lost {
        try await waitFor("interrupt") { !rpc.interrupts.isEmpty }
      }
      try await Task.sleep(for: .milliseconds(20))
      let expected = (order == .finished || order == .lost) ? [] : ["t"]
      precondition(rpc.interrupts == expected && rpc.submitted == ["command"])
      rpc.emit("turn/completed", done)
      precondition(!chat.running && !chat.stopping && chat.lastStatus == (order == .lost ? "unknown" : "interrupted"))
    }
    print("PASS stop before dispatch, early turn events, single interrupt and late acknowledgements")
  }
  @MainActor static func checkQuestions() {
    func checkRetired(_ card: Consent, line: UInt = #line) {
      // A retained view can still receive an option click or final field edit.
      let form = card.form!, question = form.questions[0]
      precondition(!form.active && form.answers.isEmpty && form.unanswered.isEmpty, line: line)
      form.answers[question.id] = .text("迟到的编辑")
      form.answers[question.id] = .option("临时目录")
      precondition(form.answers.isEmpty && form.answer(for: question) == nil && form.result == nil, line: line)
    }
    let chat = Chat(.codex, Session(id: "demo", title: "fixture", cwd: "/tmp"), "/tmp")
    defer { chat.close() }
    chat.running = true
    chat.draft = "别动草稿"
    var replies = [JSON]()
    chat.rpc.onSend = { replies.append($0) }
    chat.event("item/tool/requestUserInput", ["threadId": "demo", "turnId": "stale", "questions": []], 0)
    precondition(chat.activeTurn.isEmpty && chat.requests.isEmpty && replies.count == 1)
    replies.removeAll()
    let choice: JSON = [
      "id": "path", "header": "目录", "question": "放在哪里？",
      "options": [["label": "临时目录", "description": "测试用"], ["label": "项目目录", "description": "保留结果"]],
    ]
    let note: JSON = ["id": "note", "question": "补充说明", "options": NSNull()]
    var params: JSON = [
      "threadId": "demo", "turnId": "t", "itemId": "ask", "isBlocking": false, "questions": [choice, note],
    ]
    func ask(_ id: Any) { chat.event("item/tool/requestUserInput", params, id) }
    ask(1)
    let card = chat.requests[0], form = card.form!
    precondition(!form.blocking && form.result == nil && card.yes == nil)
    precondition(form.active && form.unanswered.map(\.id) == ["path", "note"])
    precondition(form.questions[0].options[1].detail == "保留结果")
    form.answers["path"] = .text("临时目录")
    form.answers["note"] = .text("   ")
    chat.answer(card)
    precondition(replies.isEmpty && chat.requests.count == 1 && form.unanswered.map(\.id) == ["path", "note"])
    form.answers["note"] = .text("   保留换行\n")
    precondition(form.result == nil && form.unanswered.map(\.id) == ["path"])
    precondition(form.answer(for: form.questions[1]) == "   保留换行\n")
    form.answers["path"] = .option("未提供的选项")
    precondition(form.result == nil && form.unanswered.map(\.id) == ["path"])
    form.answers["path"] = .option("临时目录")
    precondition(form.unanswered.isEmpty && form.result != nil)
    chat.event("item/commandExecution/requestApproval",
      ["threadId": "demo", "turnId": "t", "command": "test"], "1")
    precondition(chat.requests.first?.detail == "test" && chat.requests.last?.form === form)
    chat.answer(chat.requests[0])
    precondition(replies.isEmpty)
    chat.respond(chat.requests[0], allow: false)
    precondition(form.active && form.unanswered.isEmpty && form.result != nil)
    chat.answer(card)
    checkRetired(card)
    chat.answer(card)
    precondition(chat.requests.isEmpty && replies.count == 2 && chat.draft == "别动草稿")
    precondition(replies[0].obj("result").str("decision") == "decline" && replies[1]["id"] as? Int == 1)
    let values = replies[1].obj("result").obj("answers")
    precondition(values.obj("path")["answers"] as? [String] == ["临时目录"])
    precondition(values.obj("note")["answers"] as? [String] == ["   保留换行\n"])

    var other = choice
    other["isOther"] = true
    params["questions"] = [other]
    params["isBlocking"] = true
    ask("next")
    let stale = chat.requests[0]
    stale.form!.answers["path"] = .text("另一个地方")
    precondition(stale.form!.result != nil)
    ask("next")
    checkRetired(stale)
    chat.answer(stale)
    precondition(replies.count == 2 && chat.requests[0].form!.result == nil)
    let replacement = chat.requests[0]
    replacement.form!.answers["path"] = .option("项目目录")
    chat.event("serverRequest/resolved", ["threadId": "foreign", "requestId": "next"], nil)
    chat.event("serverRequest/resolved", ["threadId": "demo", "turnId": "old", "requestId": "next"], nil)
    precondition(replacement.form!.result != nil)
    chat.event("serverRequest/resolved", ["threadId": "demo", "requestId": "next"], nil)
    checkRetired(replacement)
    chat.answer(replacement)
    precondition(chat.requests.isEmpty && replies.count == 2)

    ask("invalid")
    let retired = chat.requests[0]
    retired.form!.answers["path"] = .text("不要提交")
    params["questions"] = [choice, choice]
    ask("invalid")
    checkRetired(retired)
    chat.answer(retired)
    params["questions"] = [note]
    params["turnId"] = "other"
    ask("foreign")
    precondition(chat.requests.isEmpty && replies.count == 4)
    params["turnId"] = "t"
    ask("skip")
    let skipped = chat.requests[0]
    skipped.form!.answers["note"] = .text("跳过时丢弃")
    var secret = note
    secret["isSecret"] = true
    params["questions"] = [secret]
    ask("stop")
    let stopped = chat.requests[1]
    precondition(stopped.form?.questions.first?.secret == true)
    stopped.form?.answers["note"] = .text("不发送")
    chat.respond(skipped, allow: false)
    checkRetired(skipped)
    precondition(chat.requests.first?.form === stopped.form && stopped.form?.answers["note"] == .text("不发送"))
    chat.stop()
    checkRetired(stopped)
    precondition(chat.requests.isEmpty && replies.count == 6 && chat.draft == "别动草稿")
    for packet in replies.dropFirst(2) {
      let result = packet.obj("result")
      precondition(result.count == 1 && (result["answers"] as? JSON)?.isEmpty == true)
    }
    for end in ["completed", "interrupted", "disconnect", "close"] {
      let tab = Chat(.codex, Session(id: "demo", title: "fixture", cwd: "/tmp"), "/tmp")
      defer { tab.close() }
      tab.running = true
      tab.draft = "原稿"
      for key in [1, 2] {
        tab.event("item/tool/requestUserInput", params, key)
        tab.requests.last!.form!.answers["note"] = .text("仅当前请求可见")
      }
      let held = tab.requests
      precondition(held.count == 2 && held.allSatisfy { $0.form?.result != nil })
      switch end {
      case "disconnect": tab.rpc.onLoss?("fixture")
      case "close": tab.close()
      default: tab.rpc.emit("turn/completed", ["turn": ["id": "t", "status": end]])
      }
      precondition(tab.requests.isEmpty && tab.workspaceDraft.text == "原稿" && tab.lines.isEmpty)
      for pending in held {
        checkRetired(pending)
        tab.answer(pending)
      }
    }
    print("PASS question progress, replies, queue order, draft isolation and stale edits after every exit")
  }
  @MainActor static func checkApprovals() {
    let chat = Chat(.codex, Session(id: "demo", title: "fixture", cwd: "/tmp"), "/tmp")
    defer { chat.close() }
    chat.running = true
    var replies = [JSON]()
    chat.rpc.onSend = { replies.append($0) }
    func ask(_ key: Any, _ command: String) {
      chat.event("item/commandExecution/requestApproval",
        ["threadId": "demo", "turnId": "t", "command": command], key)
    }
    ask(1, "first")
    ask("1", "second")
    let stale = chat.requests[0]
    ask(1, "replacement")
    ask(NSNumber(value: true), "invalid")
    chat.rpc.emit("serverRequest/resolved", ["requestId": NSNumber(value: true)])
    chat.respond(stale, allow: true)
    chat.event("serverRequest/resolved", ["threadId": "demo", "turnId": "old", "requestId": 1], nil)
    precondition(replies.isEmpty && chat.requests.map(\.detail) == ["replacement", "second"])
    chat.rpc.emit("serverRequest/resolved", ["requestId": 1])
    precondition(chat.requests.map(\.detail) == ["second"])
    chat.rpc.emit("turn/completed", ["turn": ["id": "old", "status": "completed"]])
    precondition(chat.running && chat.activeTurn == "t")

    let patch: JSON = ["type": "fileChange", "id": "edit", "changes": [["path": "note", "diff": "+line"]]]
    let request: JSON = ["threadId": "demo", "turnId": "t", "itemId": "edit"]
    chat.lines = [Chat.line(patch, turn: "old")!]
    chat.event("item/fileChange/requestApproval", request, 2)
    precondition(chat.requests.last?.detail.isEmpty == true && chat.requests.last?.yes == nil)
    chat.lines.append(Chat.line(patch, turn: "t")!)
    chat.event("item/fileChange/requestApproval", request, 2)
    precondition(chat.requests.last?.detail.contains("note\n+line") == true && chat.requests.last?.yes != nil)
    chat.stop()
    precondition(chat.requests.isEmpty && replies.count == 2)
    precondition(replies.allSatisfy { $0.obj("result").str("decision") == "decline" })
    print("PASS typed approval IDs, replaced cards, stale resolutions, turn-scoped patches and stop")
  }
  @MainActor static func checkUnavailableResume(_ chat: Chat, timeout: Bool) async throws {
    let rpc = chat.rpc
    chat.ready = true
    chat.submit()
    try await waitFor("unavailable resume") { rpc.resume != nil }
    chat.draft = "another"
    if timeout {
      rpc.resume?.resume(throwing: RPCTimeout(method: "thread/resume"))
    } else {
      // The user can still page back while resume is in flight.
      chat.historyReady = true
      chat.earlier = "cursor"
      var page: CheckedContinuation<Void, Never>?
      rpc.read = { method, params in
        precondition(method == "thread/turns/list" && params.str("cursor") == "cursor")
        await withCheckedContinuation { page = $0 }
        return ["page": HistoryPage([])]
      }
      let loading = Task { await chat.older() }
      try await waitFor("older page") { page != nil }
      rpc.resumeStatus = "active"
      rpc.resume?.resume()
      try await waitFor("busy resume") { !chat.running }
      precondition(chat.link == .occupied && !chat.ready && chat.loadingOlder && rpc.connected)
      page?.resume()
      let loaded = await loading.value
      precondition(loaded && !chat.loadingOlder)
    }
    try await waitFor("blocked send") { !chat.running }
    precondition(!chat.ready && !rpc.connected && chat.lines.isEmpty)
    precondition(chat.draft == "next\nanother" && rpc.submitted.isEmpty && rpc.interrupts.isEmpty)
    chat.retryReading()
    try await waitFor("read-only retry") { chat.ready }
    precondition(chat.rpc !== rpc && !chat.attached && chat.canSend)
    precondition(chat.draft == "next\nanother" && chat.rpc.submitted.isEmpty)
  }
  @MainActor static func checkStartFailure() async throws {
    enum Phase: CaseIterable { case queued, written, active, queuedAfterLoss, rejectedAfterLoss, rejected }
    for phase in Phase.allCases {
      let chat = Chat(.codex, Session(id: "demo", title: "fixture", cwd: "/tmp"), "/tmp")
      defer { chat.close() }
      let rejected = phase == .rejected || phase == .rejectedAfterLoss
      let priorLoss = phase == .queuedAfterLoss || phase == .rejectedAfterLoss
      var notices = [String]()
      chat.changed = { notices.append($0) }
      func recover(_ status: String) async throws {
        let reader: RPC.Reader = { method, _ in
          switch method {
          case "thread/turns/list":
            let item: JSON = ["id": "i", "type": "agentMessage", "text": "kept"]
            let id = phase == .active ? "t" : "old"
            return ["page": HistoryPage([["id": id, "status": status, "items": [item]]])]
          case "thread/read": return ["thread": ["id": "demo"]]
          case "model/list": return [:]
          default: preconditionFailure("unexpected RPC \(method)")
          }
        }
        if chat.ready {
          let submitted = chat.rpc.submitted
          chat.rpc.read = reader
          chat.reconcile(force: true)
          try await waitFor("sync after rejection") { chat.link != .refreshing }
          precondition(chat.rpc.submitted == submitted)
        } else {
          RPC.nextReader = reader
          chat.retryReading()
          try await waitFor("read after timeout") { chat.ready }
          precondition(chat.rpc.submitted.isEmpty)
        }
        precondition(!chat.attached && !chat.running)
      }
      if priorLoss {
        chat.ready = true
        chat.attached = true
        chat.draft = "prior"
        chat.submit()
        try await waitFor("prior start") { chat.rpc.start != nil }
        chat.rpc.returnedID = "old"
        chat.rpc.start?.resume()
        try await waitFor("prior turn") { chat.activeTurn == "old" }
        chat.rpc.onLoss?("fixture")
        try await recover("unknown")
        chat.rpc.read = nil
        precondition(chat.lastStatus == "unknown" && chat.promptReceipt?.surrogate == "old/pending")
      }
      let rpc = chat.rpc, previous = chat.lines.map(\.id)
      let receipt = chat.promptReceipt
      let raw = " \trequest\r\n", next = "  e\u{301}🙂\n"
      let first = Attachment(data: Data([1])), second = Attachment(data: Data([2]))
      chat.ready = true
      chat.attached = !rejected
      chat.draft = raw
      chat.photos = [first]
      chat.submit()
      if rejected {
        try await waitFor("successful resume") { rpc.resume != nil }
        rpc.resume?.resume()
      }
      try await waitFor("outgoing prompt") { rpc.start != nil }
      chat.draft = next
      chat.photos = [second]
      if phase == .active { rpc.emit("turn/started", ["turn": ["id": "t"]]) }
      if phase == .queued { chat.stop() }
      if rejected { rpc.start?.resume(throwing: Issue("start refused")) }
      else { rpc.start?.resume(throwing: RPCTimeout(method: "turn/start", unsent: phase != .written)) }
      try await waitFor("start failure") { !chat.running }
      precondition(chat.ready == rejected && rpc.connected == rejected && !chat.attached)
      precondition(!chat.stopping && rpc.interrupts.isEmpty)
      if phase == .rejected {
        precondition(chat.lastStatus == "failed" && notices.last == "执行失败" && chat.error == "start refused")
      } else {
        precondition(chat.lastStatus == (phase == .queued ? "" : "unknown"))
        precondition(notices.last == (phase == .queued ? "消息未发送" : "结果待确认"))
      }
      if phase == .active {
        precondition(chat.lines.last?.id == "t/pending" && chat.photos.map(\.id) == [second.id])
        precondition(chat.draft.utf8.elementsEqual(next.utf8))
      } else {
        precondition(chat.lines.map(\.id) == previous && chat.photos.map(\.id) == [first.id, second.id])
        precondition(chat.workspaceDraft.text.utf8.elementsEqual((raw + "\n" + next).utf8))
      }
      if phase == .queued || priorLoss || rejected {
        precondition(chat.promptReceipt?.local == receipt?.local && chat.promptReceipt?.surrogate == receipt?.surrogate)
        if phase != .rejected { precondition(chat.error.contains("消息未发送")) }
      }
      if phase == .rejected { continue }
      if phase == .rejectedAfterLoss {
        precondition(chat.error.contains("start refused") && chat.canSend)
      }
      let draft = chat.draft
      try await recover("completed")
      precondition((chat.rpc === rpc) == rejected && chat.draft.utf8.elementsEqual(draft.utf8))
      precondition(chat.lastStatus == (phase == .written ? "unknown" : "completed"))
      if priorLoss { precondition(notices.last == "已完成") }
    }
    print("PASS queued and written timeouts, explicit start rejections, drafts and prior unknown result")
  }
  @MainActor static func checkRecoveredReplay(accepted: Bool) async throws {
    let chat = Chat(.codex, Session(id: "demo", title: "fixture", cwd: "/tmp"), "/tmp")
    defer { chat.close() }
    chat.ready = true
    chat.attached = true
    chat.draft = "first"
    chat.submit()
    try await waitFor("unacknowledged send") { chat.rpc.start != nil }
    chat.rpc.start?.resume(throwing: RPCTimeout(method: "turn/start"))
    try await waitFor("missing turn ID") { !chat.running }
    precondition(chat.lastStatus == "unknown" && chat.draft == "first")
    let history: RPC.Reader = { method, params in
      switch method {
      case "thread/turns/list":
        let older = params.str("cursor") == "earlier"
        let row: JSON = ["id": "q", "type": "userMessage",
          "content": [["type": "text", "text": older ? "earlier" : "first"]]]
        var page = HistoryPage([["id": older ? "prior" : "old", "status": older ? "completed" : "unknown",
          "items": [row]]])
        if !older { page.next = "earlier" }
        return ["page": page]
      case "thread/read": return ["thread": ["id": "demo"]]
      case "model/list": return [:]
      default: preconditionFailure("unexpected RPC \(method)")
      }
    }
    RPC.nextReader = history
    chat.retryReading()
    try await waitFor("reconnect after unknown start") { chat.ready }
    let rpc = chat.rpc
    rpc.read = nil
    chat.draft = "second"
    chat.submit()
    try await waitFor("resume after unknown start") { rpc.resume != nil }
    rpc.resume?.resume()
    try await waitFor("second prompt written") { rpc.start != nil }
    rpc.read = history
    let loaded = await chat.older()
    precondition(loaded && rpc.submitted == ["second"])
    chat.draft = "next"
    // A replay between write and receipt cannot enable steering, retire
    // the new request, or silence a rejection of the new request.
    for id in ["old", "prior"] {
      rpc.onEvent?("turn/started", ["threadId": "demo", "turnId": id], nil)
      precondition(chat.activeTurn.isEmpty && !chat.canSupplement)
      rpc.onEvent?("turn/completed", ["threadId": "demo", "turn": ["id": id, "status": "completed"]], nil)
      precondition(chat.running && chat.lastStatus.isEmpty)
    }
    guard accepted else {
      rpc.start?.resume(throwing: Issue("second refused"))
      try await waitFor("second rejection") { !chat.running }
      precondition(chat.draft == "second\nnext" && chat.error.contains("second refused"))
      precondition(chat.lines.map(\.id) == ["prior/q", "old/q"])
      return
    }
    rpc.start?.resume()
    try await waitFor("second accepted") { chat.activeTurn == "t" }
    precondition(chat.draft == "next" && chat.canSupplement)
    var steered = [String]()
    rpc.read = { method, params in
      precondition(method == "turn/steer")
      steered.append(params.str("expectedTurnId"))
      return ["turnId": "t"]
    }
    chat.draft = "extra"
    chat.supplement()
    chat.draft = "next"
    try await waitFor("steer accepted") { !chat.awaitingSupplement }
    precondition(steered == ["t"] && chat.supplementNotice.isEmpty)
    rpc.read = nil
    chat.stop()
    try await waitFor("interrupt new turn") { !rpc.interrupts.isEmpty }
    precondition(rpc.interrupts == ["t"])
    rpc.emit("item/completed", ["item": ["type": "agentMessage", "id": "r", "text": "answer"]])
    rpc.emit("turn/completed", ["turn": ["id": "t", "status": "interrupted"]])
    precondition(!chat.running && chat.lastStatus == "interrupted" && chat.draft == "next")
    precondition(chat.lines.suffix(2).map(\.text) == ["second", "answer"])
    precondition(chat.lines.last?.id == "t/r" && chat.error.isEmpty)
  }
  @MainActor static func checkHistoryRestore() async {
    enum Scenario: CaseIterable {
      case restored, stillEmpty, active, indexed, empty, wrongID, busyOnResume, wrongResumeID
    }
    for scenario in Scenario.allCases {
      let chat = Chat(.codex, Session(id: "demo", title: "fixture", cwd: "/tmp"), "/tmp")
      defer { chat.close() }
      let draft = "  保留 e\u{301}\r\n", photo = Attachment(data: Data([1]))
      chat.draft = draft
      chat.photos = [photo]
      chat.mode = .fullAccess
      let initial = chat.rpc
      let shouldResume = [Scenario.restored, .stillEmpty, .busyOnResume, .wrongResumeID].contains(scenario)
      var pages = 0, reads = 0, resumes = 0
      func reader(restoring: Bool) -> RPC.Reader {
        { method, params in
          if method == "model/list" { return [:] }
          precondition(params.str("threadId") == "demo")
          switch method {
          case "thread/turns/list":
            pages += 1
            if restoring && (scenario == .indexed || (scenario == .restored && resumes == 1)) {
              let item: JSON = ["id": "i", "type": "agentMessage", "text": "历史消息"]
              return ["page": HistoryPage([["id": "old", "status": "completed", "items": [item]]])]
            }
            return ["page": HistoryPage([])]
          case "thread/read":
            precondition(params["includeTurns"] as? Bool == false)
            reads += 1
            let busy = restoring && scenario == .active
            let thread: JSON = ["id": scenario == .wrongID ? "other" : "demo", "historyMode": "paginated",
              "preview": scenario == .empty ? "" : "历史消息", "status": ["type": busy ? "active" : "notLoaded"]]
            return ["thread": thread]
          case "thread/resume":
            precondition(restoring && shouldResume)
            precondition(pages == 4 && reads == 2 && resumes == 0)
            precondition(params["excludeTurns"] as? Bool == true && params.str("sandbox") == "read-only")
            resumes += 1
            let id = scenario == .wrongResumeID ? "other" : "demo"
            let status = scenario == .busyOnResume ? "active" : "idle"
            return ["thread": ["id": id, "status": ["type": status]] as JSON]
          default: preconditionFailure("unexpected RPC \(method) during history recovery")
          }
        }
      }
      RPC.nextReader = reader(restoring: false)
      await chat.open()
      precondition(pages == 2 && reads == 1 && resumes == 0)
      if scenario == .empty || scenario == .wrongID {
        precondition(!chat.needsHistoryRestore && chat.ready == (scenario == .empty) && chat.historyReady == chat.ready)
      } else {
        precondition(chat.needsHistoryRestore && !chat.ready && !chat.historyReady && !chat.canSend)
        chat.retryReading()
        chat.reconcile(force: true)
        chat.submit()
        precondition(!chat.running && chat.draft.utf8.elementsEqual(draft.utf8))
        RPC.nextReader = reader(restoring: true)
        await chat.restoreHistory()
        precondition(chat.rpc !== initial && !initial.connected && RPC.nextReader == nil)
        let repaired = scenario == .restored || scenario == .indexed
        precondition(chat.ready == repaired && chat.canSend == repaired && chat.historyReady == repaired)
        precondition(chat.needsHistoryRestore == (scenario == .stillEmpty))
        precondition(resumes == (shouldResume ? 1 : 0))
        if scenario == .active || scenario == .busyOnResume { precondition(chat.link == .occupied) }
        if scenario == .stillEmpty { precondition(pages > 4) }
        if scenario == .wrongResumeID || scenario == .busyOnResume { precondition(pages == 4) }
        precondition(chat.lines.map(\.id) == (repaired ? ["old/i"] : []))
      }
      precondition(!chat.running && chat.draft.utf8.elementsEqual(draft.utf8) && chat.photos.first?.id == photo.id)
    }
    print("PASS explicit read-only history restore, still missing, active or indexed peer, empty and mismatched sessions")
  }

  @MainActor static func checkLegacyHistory() async throws {
    // CLI 0.130 gates both pagination and excludeTurns behind experimentalApi.
    for legacy in [false, true] {
      let chat = Chat(.codex, Session(id: "demo", title: "fixture", cwd: "/tmp"), "/tmp")
      defer { chat.close() }
      chat.draft = "new"
      let item: JSON = ["type": "userMessage", "id": "q", "content": [["type": "text", "text": "old"]]]
      let turns: [JSON] = [["id": "prior", "status": "completed", "items": [item]]]
      var fullReads = 0, resumes = 0, sent = [String]()
      var submitted = false
      RPC.nextReader = { method, params in
        if method == "model/list" { return [:] }
        precondition(params.str("threadId") == "demo")
        switch method {
        case "thread/turns/list":
          precondition(fullReads == 0)
          throw Issue(legacy ? "thread/turns/list requires experimentalApi capability"
            : "another method requires experimentalApi capability")
        case "thread/read":
          precondition(legacy)
          var thread: JSON = ["id": "demo", "status": ["type": "notLoaded"], "preview": "old"]
          if params["includeTurns"] as? Bool == true {
            fullReads += 1
            thread["turns"] = turns
          }
          return ["thread": thread]
        case "thread/resume":
          precondition(submitted && resumes == 0 && params["excludeTurns"] == nil)
          resumes += 1
          return ["thread": ["id": "demo", "status": ["type": "idle"], "turns": turns] as JSON]
        case "turn/start":
          precondition(submitted && resumes == 1 && sent.isEmpty)
          sent = params.rows("input").map { $0.str("text") }
          return ["turn": ["id": "t", "status": "inProgress"]]
        default: preconditionFailure("unexpected legacy RPC \(method)")
        }
      }
      await chat.open()
      precondition(chat.ready == legacy && chat.usesFullHistory == legacy && !chat.needsHistoryRestore)
      precondition(chat.draft == "new" && sent.isEmpty && resumes == 0)
      guard legacy else { continue }
      precondition(fullReads == 1 && chat.historyReady && chat.lines.map(\.id) == ["prior/q"])
      chat.reconcile(force: true)
      try await waitFor("legacy refresh") { chat.link != .refreshing }
      precondition(fullReads == 2 && chat.usesFullHistory && chat.canSend)
      submitted = true
      chat.submit()
      try await waitFor("legacy send") { chat.activeTurn == "t" }
      precondition(sent == ["new"] && chat.lines.map(\.text) == ["old", "new"])
      chat.rpc.emit("turn/completed", ["turn": ["id": "t", "status": "completed"]])
    }
    print("PASS legacy pagination capability fallback and one explicit send without excludeTurns or replay")
  }

  @MainActor static func checkConnections() async throws {
    try await checkRecoveredReplay(accepted: false)
    try await checkRecoveredReplay(accepted: true)
    print("PASS reconnect ignores prior turns, restores a rejected send and steers or stops only its successor")
    enum Scenario: CaseIterable {
      case invalid, occupied, busyLater, timeout, obsoleteTimeout, recovered, resumeTimeout, resumeBusy
    }
    for scenario in Scenario.allCases {
      let chat = Chat(.codex, Session(id: "demo", title: "fixture", cwd: "/tmp"), "/tmp")
      defer { chat.close() }
      chat.draft = "next"
      let rpc = chat.rpc
      var opened = false
      var pending: CheckedContinuation<Void, Error>?
      RPC.nextReader = { method, _ in
        switch method {
        case "thread/turns/list":
          if scenario == .invalid { throw Issue("fixture") }
          let item: JSON = ["id": "i", "type": "agentMessage", "text": "kept"]
          let status = scenario == .recovered ? "unknown" : "completed"
          return ["page": HistoryPage([["id": "old", "status": status, "items": [item]]])]
        case "thread/read":
          if opened && scenario == .timeout { throw RPCTimeout(method: method) }
          if opened && scenario == .obsoleteTimeout {
            try await withCheckedThrowingContinuation { pending = $0 }
          }
          let busy = scenario == .occupied || (opened && scenario == .busyLater)
          return ["thread": ["id": "demo", "status": ["type": busy ? "active" : "idle"]] as JSON]
        case "model/list":
          opened = true
          return [:]
        default: preconditionFailure("unexpected RPC \(method)")
        }
      }
      if scenario == .resumeTimeout || scenario == .resumeBusy {
        try await checkUnavailableResume(chat, timeout: scenario == .resumeTimeout)
        continue
      }
      if scenario == .recovered {
        chat.running = true
        chat.activeTurn = "old"
        rpc.onLoss?("fixture")
        chat.retryReading()
        try await waitFor("retry") { chat.ready }
        let fresh = chat.rpc
        precondition(fresh !== rpc && !rpc.connected && fresh.connected)
        precondition(chat.lastStatus == "unknown" && chat.draft == "next" && !chat.attached)
        fresh.read = nil
        chat.submit()
        chat.stop()
        precondition(chat.lastStatus == "unknown" && chat.draft == "next")
        chat.submit()
        try await waitFor("failed resume") { fresh.resume != nil }
        fresh.resume?.resume(throwing: Issue("fixture"))
        fresh.resume = nil
        try await waitFor("resume failure") { !chat.running }
        precondition(chat.lastStatus == "unknown" && chat.draft == "next")
        chat.submit()
        try await waitFor("resume") { fresh.resume != nil }
        fresh.resume?.resume()
        try await waitFor("new request") { fresh.start != nil }
        chat.stop()
        let stale: JSON = ["threadId": "demo", "turnId": "old", "turn": ["id": "old"]]
        fresh.onEvent?("turn/started", stale, nil)
        fresh.onEvent?("turn/completed", stale, nil)
        rpc.emit("turn/started", ["turn": ["id": "t"]])
        precondition(chat.running && chat.stopping && chat.activeTurn.isEmpty)
        fresh.start?.resume()
        try await waitFor("new interrupt") { !fresh.interrupts.isEmpty }
        precondition(fresh.interrupts == ["t"] && fresh.submitted == ["next"])
        fresh.emit("turn/completed", ["turn": ["id": "t", "status": "interrupted"]])
        precondition(!chat.running && chat.lastStatus == "interrupted")
        continue
      }
      await chat.open()
      if scenario != .invalid { precondition(chat.lines.last?.text == "kept") }
      if scenario != .invalid && scenario != .occupied {
        precondition(chat.ready && rpc.connected)
        chat.reconcile(force: true)
        if scenario == .obsoleteTimeout {
          try await waitFor("metadata") { pending != nil }
          chat.running = true
          chat.activeTurn = "live"
          pending?.resume(throwing: RPCTimeout(method: "thread/read"))
        }
        try await waitFor("refresh") { chat.link != .refreshing }
      }
      if scenario == .obsoleteTimeout {
        precondition(chat.ready && rpc.connected && chat.running && chat.activeTurn == "live")
      } else {
        precondition(!chat.ready && !rpc.connected)
        if scenario == .occupied || scenario == .busyLater { precondition(chat.link == .occupied) }
        if scenario == .invalid { precondition(chat.link == .offline) }
      }
      precondition(chat.draft == "next" && rpc.submitted.isEmpty)
    }
    print("PASS idle CLI cleanup, occupied threads, in-flight pages, timeouts and read-only reconnect")
  }
  #if canImport(AppKit)
  @MainActor static func checkQueueEditor(_ root: String) async throws {
    let model = Model()
    model.storage = URL(fileURLWithPath: root).appendingPathComponent("queued.plist")
    let chat = Chat(.codex, Session(id: "demo", title: "排队测试", cwd: root), root)
    model.register(chat)
    model.chat = chat
    chat.changed = nil
    chat.ready = true
    chat.attached = true
    var starts = [String](), extras = [String](), images = [[Data]]()
    chat.rpc.read = { method, params in
      if method == "thread/read" {
        return ["thread": ["id": "demo", "cwd": root, "status": ["type": "idle"]] as JSON]
      }
      let message = WireUserMessage(params.rows("input"))
      if method == "turn/steer" {
        extras.append(message.text)
        images.append(message.images)
        return ["turnId": params.str("expectedTurnId")]
      }
      precondition(method == "turn/start")
      starts.append(message.text)
      return ["turn": ["id": "t\(starts.count)", "status": "inProgress"]]
    }
    chat.draft = "检查改动"
    chat.submit()
    try await waitFor("initial turn") { chat.activeTurn == "t1" }
    let host = NSHostingView(rootView: Conversation(chat: chat, collapsed: false, meter: model.meter)
      .background(Color(nsColor: .textBackgroundColor)))
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 640, height: 480),
      styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.orderFront(nil)
    defer { window.orderOut(nil); chat.close(); model.pendingSave?.cancel() }
    func editor(in view: NSView) -> MessageView? {
      if let input = view as? MessageView { return input }
      for child in view.subviews { if let input = editor(in: child) { return input } }
      return nil
    }
    func press(_ label: String) async throws {
      for _ in 0..<10 {
        host.layoutSubtreeIfNeeded()
        var pending: [Any] = [host]
        var seen = Set<ObjectIdentifier>()
        while let node = pending.popLast() {
          guard let element = node as? any NSAccessibilityProtocol,
            seen.insert(ObjectIdentifier(element)).inserted else { continue }
          if element.accessibilityRole() == .button,
            element.accessibilityLabel() == label || element.accessibilityTitle() == label,
            element.accessibilityPerformPress() { return }
          pending += element.accessibilityChildren() ?? []
          if let view = node as? NSView { pending += view.subviews }
        }
        try await Task.sleep(for: .milliseconds(20))
      }
      // Offscreen SwiftUI hosts don't always expose the accessibility
      // tree. The fixture uses one line, one queued message and no panel.
      let right = host.bounds.width
      let point: CGPoint = switch label {
      case "补充当前任务": .init(x: right - 200, y: 55)
      case "本轮结束后发送", "本轮后确认发送": .init(x: right - 88, y: 55)
      case "编辑排队消息": .init(x: right - 79, y: 130)
      case "撤回排队消息": .init(x: right - 47, y: 130)
      case "发送排队消息": .init(x: right - 112, y: 104)
      default: throw Issue("cannot press \(label)")
      }
      for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        window.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
      }
    }
    func capture(_ name: String) async throws {
      try await Task.sleep(for: .milliseconds(380))
      host.layoutSubtreeIfNeeded()
      guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Issue(name) }
      host.cacheDisplay(in: host.bounds, to: image)
      try image.representation(using: .png, properties: [:])?.write(
        to: URL(fileURLWithPath: root).appendingPathComponent(name + ".png"))
    }
    try await waitFor("queue editor") { editor(in: host)?.send != nil }
    let input = editor(in: host)!
    func type(_ text: String) {
      precondition(window.makeFirstResponder(input))
      input.insertText(text, replacementRange: NSRange(location: 0, length: input.string.utf16.count))
    }
    type("只检查关键路径")
    try await capture("queue-actions")
    try await press("补充当前任务")
    try await waitFor("steer") { !chat.awaitingSupplement && extras == ["只检查关键路径"] }
    // Reuse the fixture screenshot, never the user's pasteboard or files.
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let png = try Data(contentsOf: URL(fileURLWithPath: root).appendingPathComponent("queue-actions.png"))
    precondition(board.setData(png, forType: .png))
    for caption in ["", "请看这张图"] {
      if !caption.isEmpty { type(caption) }
      precondition(input.attach(board))
      try await waitFor("paste during reply") { !chat.importingImages && chat.photos.count == 1 }
      let picture = chat.photos[0].data
      precondition(chat.canSupplement && !chat.canQueue)
      if caption.isEmpty {
        try await capture("supplement-image")
        try await press("补充当前任务")
      } else {
        let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
          windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
          isARepeat: false, keyCode: 36)!
        precondition(window.makeFirstResponder(input) && input.performKeyEquivalent(with: key))
      }
      try await waitFor("native image steer") { !chat.awaitingSupplement && extras.last == caption }
      precondition(images.last == [picture] && chat.photos.isEmpty && input.string.isEmpty)
      precondition(chat.activeTurn == "t1" && starts.count == 1 && input.undoManager?.canUndo != true)
    }
    precondition(extras == ["只检查关键路径", "", "请看这张图"] && chat.error.isEmpty)
    print("PASS native image paste, image-only steer button and captioned Command-Return")
    type("补充测试")
    try await press("本轮结束后发送")
    try await waitFor("queue") { input.string.isEmpty && chat.queuedMessages.count == 1 }
    precondition(chat.draft.isEmpty && chat.hasEditorDraft)
    precondition(input.undoManager?.canUndo != true)
    type("原有草稿")
    try await capture("queue")
    try await press("编辑排队消息")
    try await waitFor("edit") { input.string == "原有草稿\n补充测试" && chat.queuedMessages.isEmpty }
    type("稍后发送")
    try await press("本轮结束后发送")
    try await waitFor("requeue") { chat.queuedMessages.count == 1 }
    type("保留这一段")
    try await press("撤回排队消息")
    try await waitFor("withdraw") { chat.queuedMessages.isEmpty }
    precondition(input.string == "保留这一段" && chat.draft == input.string)
    try await press("本轮结束后发送")
    try await waitFor("final queue") { chat.queuedMessages.count == 1 }
    type("还在")
    input.setMarkedText("xie", selectedRange: NSRange(location: 3, length: 0),
      replacementRange: NSRange(location: 2, length: 0))
    chat.event("turn/completed", ["threadId": "demo", "turn": ["id": "t1", "status": "completed"]], nil)
    try await waitFor("next turn") { chat.activeTurn == "t2" }
    precondition(starts == ["检查改动", "保留这一段"] && input.hasMarkedText() && input.string == "还在xie")
    input.setMarkedText("写", selectedRange: NSRange(location: 1, length: 0),
      replacementRange: input.markedRange())
    input.finishComposition()
    precondition(chat.draft == "还在写")
    try await press("本轮结束后发送")
    try await waitFor("queue confirmed text") { chat.queuedMessages.first?.text == "还在写" }
    type("这条也保留")
    model.chat = nil
    precondition(chat.queuePaused && model.save())
    var file = WorkspaceFile(model.storage)
    precondition(file.read().first?.restoredDraft == "还在写\n这条也保留")
    let restored = Model()
    restored.storage = model.storage
    restored.restore()
    precondition(restored.tabs.first?.draft == "还在写\n这条也保留" && restored.tabs.first?.queuedMessages.isEmpty == true)
    restored.tabs.first?.close()
    restored.pendingSave?.cancel()
    model.chat = chat
    window.setContentSize(NSSize(width: 395, height: 480))
    try await capture("queue-paused")
    chat.event("turn/completed", ["threadId": "demo", "turn": ["id": "t2", "status": "completed"]], nil)
    precondition(!chat.running && starts.count == 2 && chat.queuePaused)
    print("PASS native supplement, queue, edit, withdraw, IME, tab switch and workspace recovery")
    chat.withdrawQueued(chat.queuedMessages[0].id)
    window.setContentSize(NSSize(width: 640, height: 480))
    chat.rpc.shared = true
    chat.event("turn/started", ["threadId": "demo", "turn": ["id": "phone"]], nil)
    type("接力后手动发送")
    try await press("本轮后确认发送")
    try await waitFor("queue shared message") { chat.queuedMessages.count == 1 && input.string.isEmpty }
    chat.event("turn/completed", ["threadId": "demo", "turn": ["id": "phone", "status": "completed"]], nil)
    try await capture("queue-shared")
    precondition(chat.canConfirmQueued && starts.count == 2)
    try await press("发送排队消息")
    try await waitFor("confirm shared queue") { chat.activeTurn == "t3" }
    precondition(starts == ["检查改动", "保留这一段", "接力后手动发送"])
    print("PASS native shared queue and explicit confirmation after phone completion")
  }

  @MainActor static func checkSupplementSave(_ root: String) async throws {
    let model = Model()
    model.storage = URL(fileURLWithPath: root).appendingPathComponent("pending-supplement.plist")
    let chat = Chat(.codex, Session(id: "demo", title: "fixture", cwd: root), root)
    model.register(chat)
    defer { chat.close(); model.pendingSave?.cancel() }
    chat.changed = nil // No alert should be needed to keep this inactive tab in the snapshot.
    chat.ready = true
    chat.running = true
    chat.activeTurn = "t"
    let text = "  这一条补充\r\n"
    chat.draft = text
    let image = Attachment(data: Data([42]))
    chat.photos = [image]
    var waiting: CheckedContinuation<Void, Never>?
    chat.rpc.read = { method, _ in
      precondition(method == "turn/steer")
      await withCheckedContinuation { waiting = $0 }
      return ["turnId": "t"]
    }
    chat.supplement()
    try await waitFor("steer before saving") { waiting != nil }
    chat.rpc.emit("turn/completed", ["turn": ["id": "t", "status": "completed"]])
    precondition(!chat.running && chat.draft.isEmpty && model.save())
    var file = WorkspaceFile(model.storage)
    let rows = file.read()
    precondition(rows.count == 1 && rows[0].restoredDraft.utf8.elementsEqual(text.utf8) && rows[0].images == [image.data])
    waiting?.resume()
    try await waitFor("clear confirmed supplement") { !chat.hasDraft }
    precondition(model.pendingSave != nil && model.save() && file.read().isEmpty)
    print("PASS inactive supplement saved while waiting and removed on late receipt")
  }
  @MainActor static func checkWriterSave(_ root: String) async throws {
    let model = Model()
    model.storage = URL(fileURLWithPath: root).appendingPathComponent("pending-write.plist")
    let chat = Chat(.codex, Session(id: "demo", title: "fixture", cwd: root), root)
    model.register(chat)
    defer { chat.close(); model.pendingSave?.cancel() }
    chat.ready = true
    chat.attached = true
    let rpc = chat.rpc
    rpc.holdWrite = true
    let first = "  先检查 e\u{301}\r\n", next = "再继续"
    let a = Data([1]), b = Data([2])
    chat.draft = first
    chat.photos = [Attachment(data: a)]
    chat.submit()
    chat.draft = next
    chat.photos = [Attachment(data: b)]
    try await waitFor("pending pipe write") { rpc.start != nil }
    var file = WorkspaceFile(model.storage)
    precondition(model.save())
    let saved = file.read()[0]
    precondition(saved.restoredDraft.utf8.elementsEqual((first + "\n" + next).utf8))
    precondition(saved.images == [a, b] && chat.draft == next && chat.photos.map(\.data) == [b])
    let stale = rpc.pendingWrite!
    rpc.completeWrite()
    precondition(model.pendingSave != nil && model.save())
    let after = file.read()[0]
    precondition(after.restoredDraft == next && after.images == [b] && chat.activeTurn.isEmpty)
    rpc.start?.resume()
    rpc.start = nil
    try await waitFor("first receipt") { chat.activeTurn == "t" }
    rpc.emit("turn/completed", ["turn": ["id": "t", "status": "completed"]])

    chat.submit()
    chat.draft = "最后"
    try await waitFor("second pipe write") { rpc.start != nil }
    precondition(model.save())
    stale()
    precondition(model.pendingSave == nil && chat.workspaceDraft.text == next + "\n最后")
    // The CLI can report a turn before the writer's main-actor callback.
    rpc.returnedID = "second"
    rpc.onEvent?("turn/started", ["threadId": "demo", "turn": ["id": "second"]], nil)
    precondition(chat.activeTurn == "second")
    precondition(chat.workspaceDraft.text == "最后" && chat.workspaceDraft.photos.isEmpty)
    rpc.completeWrite()
    rpc.start?.resume()
    precondition(model.save() && file.read().first?.draft == "最后")
    print("PASS original and next draft during upload, delayed receipt and stale writer callback")
  }
  @MainActor static func checkSidebarKeys(_ root: String) {
    let model = Model(), index = RecentStore(), sessions = Sessions(), keys = SidebarKeys()
    model.storage = URL(fileURLWithPath: root).appendingPathComponent("shortcuts.plist")
    index.start(model, network: false)
    sessions.recent = index
    defer {
      keys.stop()
      index.stop()
      model.pendingSave?.cancel()
      for tab in model.tabs { tab.close() }
    }
    let first = RecentEntry(Session(id: "first", title: "第一条", cwd: root))
    let next = RecentEntry(Session(id: "next", title: "第二条", cwd: root))
    let tab = Chat(.codex, next.session, root)
    tab.ready = true
    tab.opened = true
    tab.loadingOlder = true
    tab.draft = "原草稿"
    model.register(tab)
    index.rows = [first, next]
    func slot(_ entry: RecentEntry, tab: Chat? = nil) -> SidebarKeys.Target {
      .init(id: .recent(entry.id), item: entry, chatID: tab?.id, generation: nil, filter: .all)
    }
    func publish(_ rows: [SidebarKeys.Target]?) { keys.update(rows, in: model, sessions: sessions) }
    let a = slot(first), b = slot(next, tab: tab)
    publish(nil)
    precondition(model.numberedSidebar == nil)
    publish([a, b])
    var refreshes = 0
    let observer = keys.objectWillChange.sink { refreshes += 1 }
    defer { observer.cancel() }
    keys.modifiersChanged(.command)
    publish([b, a])
    keys.modifiersChanged([.command, .shift])
    precondition(!keys.hints.held && keys.item(1)?.title == first.title)
    keys.modifiersChanged(.command)
    precondition(keys.hints.held && keys.displayed([b, a]) == [a, b] && refreshes == 0)
    index.rows.removeFirst()
    publish([b])
    keys.select(1)
    precondition(model.chat == nil && keys.item(1) == nil && keys.item(2)?.title == next.title)
    keys.modifiersChanged([])
    precondition(!keys.hints.held && keys.item(1)?.title == next.title && keys.item(2) == nil && refreshes == 1)

    index.query = "没有匹配项"
    publish(nil)
    let stale = RecentRow(item: next, query: "", generation: nil, isSearchResult: false, chat: tab,
      selected: false, pinned: false, unread: false, store: index, sessions: sessions, model: model)
    stale.select()
    precondition(model.chat == nil && model.numberedSidebar === keys)
    model.numberedSidebar?.select(1)
    precondition(model.chat === tab && tab.draft == "原草稿" && index.query.isEmpty)
    tab.archiving = true
    precondition(keys.item(1) == nil)
    tab.archiving = false
    tab.draft = ""
    precondition(!tab.hasDraft && !tab.running)
    model.dismiss(tab)
    keys.select(1)
    precondition(model.chat == nil && model.tabs.isEmpty && keys.item(1) == nil)
    publish([])
    precondition(model.numberedSidebar === keys && keys.item(9) == nil)
    publish([slot(next)])
    keys.modifiersChanged(.command)
    publish([slot(next)])
    keys.resetAccount()
    keys.modifiersChanged([])
    precondition(keys.item(1) == nil && model.numberedSidebar === keys)
    keys.stop()
    precondition(model.numberedSidebar == nil)
    print("PASS sidebar shortcuts keep identity across refresh, modifiers, missing slots, search and account reset")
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
  @MainActor static func checkRestoredPhotoUndo(_ window: NSWindow) async throws {
    let caption = "> 图 e\u{301} 📸\n\n"
    for (original, addition, rebound, steer) in [
      ("", "", false, false), ("", caption, true, false), ("\t上次\r\n", caption, false, false),
      ("", caption, true, true), ("\t上次\r\n", caption, false, true),
    ] {
      let chat = Chat(.codex, Session(id: "demo", title: "fixture", cwd: "/tmp"), "/tmp")
      defer { chat.close() }
      chat.ready = true
      chat.attached = true
      let editor = MessageView(frame: window.contentView!.bounds)
      editor.chat = chat
      editor.isRichText = false
      editor.allowsUndo = true
      if steer {
        chat.running = true
        chat.activeTurn = "active"
        chat.rpc.read = { [unowned chat] method, _ in
          precondition(method == "turn/steer")
          try await withCheckedThrowingContinuation { chat.rpc.start = $0 }
          return ["turnId": "active"]
        }
      }
      editor.send = { if steer { chat.supplement() } else { chat.submit() } }
      window.contentView = editor
      precondition(window.makeFirstResponder(editor))
      let undo = editor.undoManager!
      let sender = ComposerSender()
      func batch() -> [Attachment] { [1, 1].map { Attachment(data: Data([$0])) } }
      let first = batch()
      chat.photos = first
      chat.draft = original
      editor.syncDraft(original)
      sender.bind(editor, firstPhoto: first[0].id)
      sender.submit(chat)
      try await waitFor("photo submission") { chat.rpc.start != nil }
      let second = batch(), third = batch()
      for photos in [second, third] {
        editor.appendToDraft(addition, photos: photos, in: chat)
        try await waitFor("close draft insertion") { undo.groupingLevel == 0 }
      }
      undo.undo()
      undo.undo()
      precondition(chat.photos.isEmpty && chat.draft.isEmpty && undo.canRedo)
      chat.rpc.start?.resume(throwing: Issue("rejected"))
      chat.rpc.start = nil
      try await waitFor("photo restoration") { !chat.awaitingSupplement && chat.running == steer }
      precondition(chat.photos.map(\.id) == first.map(\.id) && chat.draft == original)
      // Rebinding clears the double-submit guard. Redo must work on
      // either side of that update, without splitting text and images.
      if rebound {
        sender.bind(editor, firstPhoto: first[0].id)
        editor.syncDraft(chat.draft)
      }
      undo.redo()
      precondition(chat.photos.map(\.id) == (first + second).map(\.id))
      undo.redo()
      precondition(chat.photos.map(\.id) == (first + second + third).map(\.id))
      let expected = [original, addition + addition].filter { !$0.isEmpty }.joined(separator: "\n")
      editor.syncDraft(chat.draft)
      precondition(editor.string.utf8.elementsEqual(expected.utf8) && chat.draft.utf8.elementsEqual(expected.utf8))
    }
    print("PASS rejected photo sends and supplements, repeated paste and grouped quote redo around editor sync")
  }
  #endif
  #if canImport(AppKit)
  @MainActor static func checkAutomaticTitles(_ root: String) async throws {
    let image = Line(kind: .user, text: "", photos: [Attachment(data: Data([1]))])
    let reply = Line(kind: .agent, text: "从截图看，这是预览工具栏")
    let tool = Line(kind: .tool, text: "private tool output")
    precondition(TitleExcerpt([image, tool]) == nil)
    precondition(TitleExcerpt([image, reply, tool])?.answer == reply.text)
    let long = Line(kind: .user, text: String(repeating: "a", count: 5000))
    precondition(TitleExcerpt([long])?.question.utf8.count == 1024)
    for bad in ["", "多行\n标题", "查看/Users/example/tmp", String(repeating: "a", count: 49)] {
      precondition(TitleExcerpt.clean(bad) == nil)
    }
    print("PASS image-only titles, excerpt bounds, tool exclusion and malformed titles")

    for scenario in ["normal", "manual", "external", "failed", "unsafe", "legacy", "existing", "disabled"] {
      let model = Model(), recent = RecentStore()
      model.storage = URL(fileURLWithPath: root).appendingPathComponent("title-test.plist")
      let existing = Session(id: "demo", title: "旧标题", cwd: root)
      let tab = Chat(.codex, scenario == "existing" ? existing : nil, root)
      model.tabs = [tab]
      var row: JSON = ["id": "demo", "preview": "图片", "modelProvider": "fixture", "cwd": root]
      RPC.nextReader = { method, _ in
        if method == "account/read" { return [:] }
        precondition(method == "thread/list")
        return ["data": [row]]
      }
      let key = "Tandem.automaticTitles"
      UserDefaults.standard.set(scenario != "disabled", forKey: key)
      defer { UserDefaults.standard.removeObject(forKey: key); recent.stop(); RPC.nextReader = nil }
      recent.start(model, network: true)
      try await waitFor("initial index") { !recent.loading && recent.rows.count == 1 }
      var writes = [String](), samples = 0
      RPC.nextReader = { method, params in
        switch method {
        case "thread/list":
          precondition(params["currentAccountOnly"] as? Bool == true)
          return ["data": [row]]
        case "thread/start":
          precondition(params["ephemeral"] as? Bool == true && params["isolatedDynamicTools"] as? Bool == true)
          return ["thread": ["id": "scratch", "ephemeral": true, "environments": [],
            "cliVersion": scenario == "legacy" ? "0.171.0" : "0.180.0",
            "modelProvider": scenario == "unsafe" ? "other" : "fixture"] as JSON]
        case "turn/start":
          samples += 1
          precondition(params.str("threadId") == "scratch")
          let input = params.rows("input")
          precondition(input.count == 1 && input[0].str("text").hasSuffix(reply.text))
          // Simulate the first list refresh racing a slower generation.
          tab.title = "[Image]"
          if scenario == "manual" {
            let sessions = Sessions()
            sessions.recent = recent
            sessions.present(.rename, .codex, existing)
            tab.title = "手动标题"
          }
          if scenario == "external" { row["name"] = "其他客户端" }
          let source = RPC.lastConnected!
          source.onEvent?("item/completed", ["threadId": "scratch", "turnId": "t",
            "item": ["type": "agentMessage", "text": "「图片工具栏」"]], nil)
          source.onEvent?("turn/completed", ["threadId": "scratch",
            "turn": ["id": "t", "status": "completed"]], nil)
          return ["turn": ["id": "t"]]
        case "thread/name/set":
          precondition(params.str("threadId") == "demo")
          writes.append(params.str("name"))
          return [:]
        default: preconditionFailure(method)
        }
      }
      tab.running = true
      tab.sessionID = "demo"
      tab.title = "图片"
      tab.lines = [image, reply, tool]
      tab.lastStatus = scenario == "failed" ? "failed" : "completed"
      tab.running = false
      if ["failed", "existing", "disabled"].contains(scenario) {
        await Task.yield()
        precondition(RPC.nextReader != nil)
      } else {
        try await waitFor("title connection closed") {
          RPC.nextReader == nil && RPC.lastConnected?.connected != true
        }
      }
      precondition(samples == (["normal", "manual", "external"].contains(scenario) ? 1 : 0))
      precondition(writes == (scenario == "normal" ? ["图片工具栏"] : []))
      if scenario == "normal" {
        precondition(tab.title == "图片工具栏" && recent.rows.first?.title == tab.title)
        tab.running = true
        tab.running = false
        await Task.yield()
        precondition(samples == 1)
      }
      if scenario == "manual" { precondition(tab.title == "手动标题") }
      print("PASS automatic title", scenario)
    }
  }
  #endif

  #if canImport(AppKit)
  @MainActor static func checkModelMenus(_ root: String) async throws {
    precondition(ModelControl.gptName("gpt-6") == "6")
    precondition(ModelControl.gptName("gpt-6.3-astra") == "6.3 Astra")
    precondition(ModelControl.gptName("gpt-6.1-luna") == "6.1 Luna")
    precondition(ModelControl.gptName("claude-sonnet") == nil && ModelControl.gptName("gpt-oss") == nil)

    let chat = Chat(.codex, nil, root)
    defer { chat.close() }
    chat.ready = true
    chat.draft = "保留草稿"
    chat.selected = "gpt-6.3-astra"
    chat.effort = "max"
    chat.choices = [Choice(id: chat.selected, name: chat.selected, levels: ["high", "max"])]
    precondition(ModelControl.blossom?.isTemplate == true)
    let label = NSHostingView(rootView: ModelControl(chat: chat))
    precondition((1...32).contains(label.fittingSize.height))
    let levels = ["low", "medium", "high", "xhigh", "max", "ultra", "high", ""]
    let models = ["A", "B", "C", "D", "E", "F"].map { Choice(id: $0, name: $0, levels: levels) }
    chat.choices = Array(models.prefix(4))
    chat.selected = "D"
    chat.effort = "low"
    let control = ModelControl(chat: chat)
    let flat = control.models(recent: ["B", "A"])
    precondition(flat.primary.map(\.id) == ["A", "B", "C", "D"] && flat.more.isEmpty)
    let flatEffort = ComposerChoices(["unknown", "low", "high"], id: \.self, preferred: ["high"])
    precondition(flatEffort.primary == ["unknown", "low", "high"] && flatEffort.more.isEmpty)

    chat.choices = models + [Choice(id: "B", name: "Duplicate"), Choice(id: "", name: "Empty")]
    let grouped = control.models(recent: ["B", "E", "F"])
    precondition(grouped.primary.map(\.name) == ["B", "D", "E"])
    precondition(grouped.more.map(\.id) == ["A", "C", "F"])
    precondition(control.efforts.primary == ["low", "medium", "high", "max"])
    precondition(control.efforts.more == ["xhigh", "ultra"])
    precondition(control.models(recent: ["D", "missing"]).primary.map(\.id) == ["A", "B", "D"])

    if #available(macOS 14.4, *) {
      func choose(_ name: String, in menu: NSMenu) throws {
        menu.update()
        guard let index = menu.items.firstIndex(where: {
          $0.title == name && $0.isEnabled && $0.submenu == nil
        }) else { throw Issue("unreachable menu item: \(name)") }
        menu.performActionForItem(at: index)
      }
      let modelMenu = NSHostingMenu(rootView: grouped.menu("更多模型", rows: control.modelItems))
      let effortMenu = NSHostingMenu(rootView: control.efforts.menu("更多强度", rows: control.effortItems))
      try await waitFor("native model and effort menu contents") {
        modelMenu.update()
        effortMenu.update()
        return modelMenu.items.first(where: { $0.title == "D" })?.state == .on
          && effortMenu.items.first(where: { $0.title == "low" })?.state == .on
      }
      guard let moreModels = modelMenu.items.first(where: { $0.title == "更多模型" })?.submenu,
        let moreEfforts = effortMenu.items.first(where: { $0.title == "更多强度" })?.submenu
      else { throw Issue("missing model and effort submenus") }
      try choose("ultra", in: moreEfforts)
      try await waitFor("effort menu action") { chat.effort == "ultra" }
      try choose("F", in: moreModels)
      try await waitFor("model menu action") { chat.selected == "F" }
      precondition(chat.effort == "ultra" && chat.draft == "保留草稿")

      let nextModels = control.models(recent: ["D", "B"])
      let nextEfforts = control.efforts
      let nextModelMenu = NSHostingMenu(rootView: nextModels.menu("更多模型", rows: control.modelItems))
      let nextEffortMenu = NSHostingMenu(rootView: nextEfforts.menu("更多强度", rows: control.effortItems))
      try await waitFor("selected overflow items move to primary menus") {
        nextModelMenu.update()
        nextEffortMenu.update()
        return nextModelMenu.items.first(where: { $0.title == "F" })?.state == .on
          && nextEffortMenu.items.first(where: { $0.title == "ultra" })?.state == .on
      }
      try choose("max", in: nextEffortMenu)
      try await waitFor("primary effort menu action") { chat.effort == "max" }
      try choose("D", in: nextModelMenu)
      try await waitFor("recent model menu action") { chat.selected == "D" }
      precondition(chat.effort == "max" && chat.draft == "保留草稿")
      print("PASS offscreen native model and effort menu actions and checkmarks")
    }
    print("PASS model names, flat and grouped choices, recents, and duplicate filtering")
  }

  @MainActor static func checkComposerChoices(_ root: String) async throws {
    let chat = Chat(.codex, nil, root)
    let prefs = UserDefaults.standard
    let key = ProjectMode.key(root)!
    defer {
      chat.close()
      prefs.removeObject(forKey: key)
      prefs.removeObject(forKey: key + ".demo")
    }
    chat.ready = true
    chat.draft = "保留草稿"
    chat.choices = [
      Choice(id: "a", name: "A", levels: ["low", "high"]),
      Choice(id: "b", name: "B", levels: ["high", "max"]),
      Choice(id: "c", name: "C", levels: ["low"]),
      Choice(id: "d", name: "D")
    ]
    chat.selected = "a"
    chat.effort = "low"
    let control = ModelControl(chat: chat)
    let stale = control.effortBinding("low")
    control.effortBinding("low").wrappedValue = true
    precondition(!chat.manualEffort)
    control.effortBinding("high").wrappedValue = true
    precondition(chat.selected == "a" && chat.effort == "high")
    control.modelBinding("b").wrappedValue = true
    stale.wrappedValue = true
    precondition(chat.selected == "b" && chat.effort == "high")
    control.effortBinding("max").wrappedValue = true
    control.modelBinding("c").wrappedValue = true
    precondition(chat.effort.isEmpty && chat.overrides()["effort"] == nil)
    control.modelBinding("d").wrappedValue = true
    control.effortBinding("high").wrappedValue = true
    precondition(chat.selected == "d" && chat.effort.isEmpty)
    control.modelBinding("a").wrappedValue = true
    control.effortBinding("high").wrappedValue = true
    print("PASS separate model and effort actions, stale and unsupported choices")

    // A changed directory default cannot silently elevate an existing draft.
    prefs.set(CodexMode.fullAccess.rawValue, forKey: key)
    ProjectMode.submit(chat)
    precondition(!chat.running && chat.draft == "保留草稿" && !chat.error.isEmpty)
    precondition(ProjectMode.choose(.workspace, for: chat, target: ProjectMode.Target(chat)!))
    var calls = [String]()
    chat.rpc.read = { method, params in
      calls.append(method)
      if method == "thread/start" {
        precondition(params.str("sandbox") == "workspace-write")
        return ["thread": ["id": "demo", "status": ["type": "idle"]] as JSON]
      }
      precondition(method == "turn/start" && params.str("approvalPolicy") == "on-request")
      precondition(params.obj("sandboxPolicy").str("type") == "workspaceWrite")
      precondition(params.str("model") == "a" && params.str("effort") == "high")
      precondition(ProjectMode.saved(key, session: "demo") == .workspace)
      precondition(ProjectMode.saved(key, session: "other") == .fullAccess)
      return ["turn": ["id": "first", "status": "inProgress"]]
    }
    ProjectMode.submit(chat)
    try await waitFor("first scoped send") { chat.activeTurn == "first" }
    control.modelBinding("b").wrappedValue = true
    control.effortBinding("low").wrappedValue = true
    precondition(chat.selected == "a" && chat.effort == "high" && ProjectMode.Target(chat) == nil)
    precondition(calls == ["thread/start", "turn/start"])
    print("PASS scoped first send, no silent escalation or changes during a turn")
  }
  #endif

  @MainActor static func run() async throws {
    #if canImport(AppKit)
      if CommandLine.arguments.contains("--focus") {
        try await checkConversationFocus(CommandLine.arguments[1])
        return
      }
      try await checkEditorEviction()
      if CommandLine.arguments.contains("--editor") { return }
      checkBackgroundDeltas()
      try await checkConnectionEvents()
    #endif
    try await checkFastMode()
    try await checkSharedArrival()
    #if canImport(AppKit)
      checkComposerCommands()
      try await checkManualCompaction()
    #endif
    if CommandLine.arguments.contains("--commands") { return }
    try await checkSharedRejoin()
    try await checkUnconfirmedSharedSend()
    try await checkSharedWake()
    try await checkQueueAfterObservedStart(CommandLine.arguments[1])
    try await checkPrivateQueueReceipt()
    try await checkMessageQueue()
    try await checkSharedQueue()
    try await checkQueueProject(CommandLine.arguments[1])
    try await checkSharedQueueReceipt()
    try await checkSupplements()
    try await checkSupplementDuringResume()
    #if canImport(AppKit)
      let root = CommandLine.arguments[1]
      let headless = CommandLine.arguments.contains("--headless")
      try await checkModelMenus(root)
      try await checkComposerChoices(root)
      if !headless { try await checkQueueEditor(root) }
      try await checkAutomaticTitles(root)
      try await checkSupplementSave(root)
      try await checkWriterSave(root)
    #endif
    try await checkPromptPreparation()
    try await checkCancelledModelChange()
    try await checkStopOrder()
    checkApprovals()
    checkQuestions()
    try await checkStartFailure()
    await checkHistoryRestore()
    try await checkLegacyHistory()
    try await checkConnections()
    #if canImport(AppKit)
    checkSidebarKeys(root)
    checkWorkspaceBytes(root)
    if headless {
      try await checkConversationFocus(root)
      precondition(NSApp.windows.allSatisfy { !$0.isVisible })
      return
    }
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
    try await checkRestoredPhotoUndo(window)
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
    func returnEvent(_ flags: NSEvent.ModifierFlags, repeating: Bool, keypad: Bool) -> NSEvent {
      let characters = keypad ? "\u{3}" : "\r"
      return NSEvent.keyEvent(with: .keyDown, location: .zero,
        modifierFlags: keypad ? flags.union(.numericPad) : flags, timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: characters,
        charactersIgnoringModifiers: characters, isARepeat: repeating, keyCode: keypad ? 76 : 36)!
    }
    func pressReturn(_ flags: NSEvent.ModifierFlags = [], repeating: Bool = false, keypad: Bool = false) {
      let event = returnEvent(flags, repeating: repeating, keypad: keypad)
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
    let secondEditor = MessageView()
    precondition(undo !== window.undoManager && undo !== secondEditor.undoManager)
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
      for requireCommand in [false, true] {
        defaults.set(requireCommand, forKey: "Tandem.commandReturn")
        type("换行")
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        let count = sent.count
        for keypad in [false, true] {
          pressReturn(.control, keypad: keypad)
          pressReturn([.command, .control], keypad: keypad)
        }
        let flags: NSEvent.ModifierFlags = requireCommand ? .command : []
        pressReturn(flags, repeating: true, keypad: true)
        precondition(sent.count == count && chat.draft == "换行\n\n\n\n")
        pressReturn(flags, keypad: true)
        precondition(sent.count == count + 1 && sent.last == "换行\n\n\n\n")
      }
      defaults.set(false, forKey: "Tandem.commandReturn")
      print("PASS Control-Return inserts a newline and keypad Enter respects the send preference")
    }
    print("PASS Return, Command-Return and buttons reveal rejected drafts before resending")
    editor.setMarkedText("周末", selectedRange: NSRange(location: 2, length: 0),
      replacementRange: NSRange(location: 0, length: 0))
    editor.syncDraft("")
    precondition(editor.hasMarkedText() && editor.string == "周末")
    precondition(!editor.performKeyEquivalent(with: returnEvent(.command, repeating: false, keypad: true)))
    precondition(editor.hasMarkedText() && editor.string == "周末" && !chat.running)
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
    #endif
  }
}
