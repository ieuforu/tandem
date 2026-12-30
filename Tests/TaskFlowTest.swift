import SwiftUI

@main @MainActor struct TaskFlowTest {
  static func main() async throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let root = URL(fileURLWithPath: CommandLine.arguments[1])
    checkHintPlacement()
    try ContextRecordChecks.run()
    try await ContextExactChecks.run()
    try await ContextActionChecks.run()
    try await ContextPanelChecks.run(root)
    try await WidgetChecks.run(root)
    try await TaskCenterChecks.run()
    try await AgentTreeChecks.run()
    try await SearchPreviewChecks.run()
    try await ReviewCommentChecks.run()
    try await switchSessions(root)
    try await annotate(root)
    precondition(!app.windows.contains(where: \.isVisible))
  }

  static func checkHintPlacement() {
    let window = CGRect(x: 0, y: 0, width: 400, height: 200)
    let size = CGSize(width: 150, height: 25)
    for flipped in [false, true] {
      for x in [0, 184, 368] {
        for y in [0, 84, 168] {
          let anchor = CGRect(x: x, y: y, width: 32, height: 32)
          let tip = ControlHint.placement(anchor: anchor, size: size, in: window, flipped: flipped)!
          precondition(window.insetBy(dx: 8, dy: 8).contains(tip) && !tip.intersects(anchor))
          if y == 84 { precondition(flipped ? tip.maxY == anchor.minY - 5 : tip.minY == anchor.maxY + 5) }
        }
      }
    }
    precondition(ControlHint.placement(anchor: window, size: size, in: window, flipped: true) == nil)
    print("PASS control hints at window edges, flipped coordinates and insufficient space")
  }

  static func layout(_ host: NSView, until ready: () -> Bool = { true }) async throws {
    for i in 0..<130 {
      host.layoutSubtreeIfNeeded()
      if i >= 6 && ready() { return }
      try await Task.sleep(for: .milliseconds(12))
    }
    throw Issue("The offscreen view never settled")
  }

  static func capture(_ host: NSView, to url: URL) throws {
    guard host.window?.isVisible == false, host.window?.isKeyWindow == false,
      let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Issue("offscreen image") }
    host.cacheDisplay(in: host.bounds, to: image)
    guard let data = image.representation(using: .png, properties: [:]) else { throw Issue("png") }
    try data.write(to: url)
  }

  static func switchSessions(_ root: URL) async throws {
    let model = Model(), store = RecentStore()
    model.storage = root.appendingPathComponent("fixture.plist")
    let rows = ["正在编辑", "检查布局", "检查搜索", "生成报告"].enumerated().map {
      Session(id: "offline-\($0.offset)", title: $0.element, cwd: root.path)
    }
    model.snapshots[.codex] = Snapshot(info: "离线", canList: true, sessions: rows)
    for row in rows {
      let chat = Chat(.codex, row, root.path)
      chat.opened = true
      chat.ready = true
      chat.historyReady = true
      chat.rpc.read = { method, _ in
        guard method == "thread/turns/list" else { throw Issue("unexpected request " + method) }
        return ["data": []]
      }
      chat.lines = [Line(id: "t/a", kind: .agent, text: "调整布局后，先检查窗口缩放，再核对搜索结果。")]
      model.register(chat)
    }
    let original = model.tabs[0], target = model.tabs[2], task = model.tabs[3]
    model.chat = original
    original.draft = "这条还没有发出去"
    target.draft = "下一步"
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 590),
      styleMask: .borderless, backing: .buffered, defer: false)
    let host = NSHostingView(rootView: Desk(model: model, index: store))
    model.workspaceWindow = window
    window.contentView = host
    defer {
      window.contentView = nil
      store.stop()
      model.pendingSave?.cancel()
      model.tabs.forEach { $0.close() }
    }
    try await layout(host) { window.firstResponder is MessageView }
    let editor = window.firstResponder as! MessageView
    let selection = NSRange(location: 2, length: 2)
    editor.setSelectedRange(selection)
    func search() async throws -> NSTextView {
      model.commands.send(.search)
      try await layout(host) { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
      return window.firstResponder as! NSTextView
    }
    let field = try await search()
    field.insertText("检查", replacementRange: field.selectedRange())
    try await layout(host) { store.query == "检查" }
    field.doCommand(by: #selector(NSResponder.moveDown(_:)))
    try await layout(host)
    try capture(host, to: root.appendingPathComponent("search.png"))
    precondition(model.chat === original && store.unread.isEmpty)
    field.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
    try await layout(host) { store.query.isEmpty }
    precondition(original.draft == "这条还没有发出去" && editor.selectedRange() == selection && model.chat === original)
    let resumed = try await search()
    guard resumed.string == "检查" && resumed.selectedRange() == NSRange(location: 0, length: 2)
    else { throw Issue("Esc lost the last query or its selection") }
    resumed.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    try await layout(host) { model.chat === target && store.query.isEmpty }
    _ = try await search()
    task.running = true
    try await layout(host)
    guard let active = store.taskGroups()[.running]?.first, active.id == task.id, store.openTask(active)
    else { throw Issue("task transition from search") }
    try await layout(host) { store.query.isEmpty && model.chat === task }
    precondition(original.draft == "这条还没有发出去" && target.draft == "下一步")
    print("PASS hidden Desk search preview, Escape, resume, Return and task routing with independent drafts")
  }

  static func annotate(_ root: URL) async throws {
    let model = Model(), chat = Chat(.codex, nil, root.path)
    model.storage = root.appendingPathComponent("review.plist")
    chat.workspace = model
    model.chat = chat
    chat.draft = "还有两处"
    let comments = ReviewComments(chat)
    let patch = try TurnPatch("""
      diff --git a/Desk.swift b/Desk.swift
      --- a/Desk.swift
      +++ b/Desk.swift
      @@ -4 +4 @@
      -  let inset = 12
      +  let inset = 16
      """)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 354, height: 370),
      styleMask: .borderless, backing: .buffered, defer: false)
    let host = NSHostingView(rootView: VStack(alignment: .leading, spacing: 8) {
      DiffRows(lines: patch.lines, rows: patch.lines.indices).environment(comments)
      Spacer()
      ReviewControls(chat: chat, comments: comments)
    }.padding(12).background(Color(nsColor: .windowBackgroundColor)))
    model.workspaceWindow = window
    window.contentView = host
    defer { window.contentView = nil; chat.close() }
    try await layout(host)
    comments.begin(patch.lines.reviewTarget(at: 5)!)
    try await layout(host) { comments.editing != nil }
    guard let field = window.firstResponder as? NSTextView else { throw Issue("review text focus") }
    field.insertText("这里保持 12，16 太宽了", replacementRange: field.selectedRange())
    try await layout(host)
    try capture(host, to: root.appendingPathComponent("comment.png"))
    guard comments.edit?.text == field.string else { throw Issue("review text binding") }
    let action = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
      characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
    guard window.performKeyEquivalent(with: action) else { throw Issue("save review with Command-Return") }
    try await layout(host) { comments.notes.count == 1 }
    try capture(host, to: root.appendingPathComponent("saved.png"))
    precondition(comments.addToDraft(in: chat))
    try await layout(host)
    guard chat.draft.hasPrefix("还有两处\n\n代码批注"), chat.draft.contains("Desk.swift:4"),
      chat.draft.hasSuffix("这里保持 12，16 太宽了"), chat.rpc.submitted.isEmpty && !chat.running
    else { throw Issue("review insert changed or submitted the draft") }
    print("PASS hidden SwiftUI diff row, text entry, save and insert into unsent draft")
  }
}
