import SwiftUI

extension SendPathTest {
  // Exercise Desk, the notification handler, navigation and real TextKit
  // responders without ordering a window, activating the app or using a CLI.
  @MainActor static func checkConversationFocus(_ root: String) async throws {
    let model = Model(), store = RecentStore()
    model.storage = URL(fileURLWithPath: root).appendingPathComponent("focus.plist")
    let a = Chat(.codex, nil, root), b = Chat(.codex, nil, root)
    let c = Chat(.codex, nil, root), d = Chat(.codex, nil, root)
    let fence = "```swift\nlet value = \"中文👩🏻‍💻\"\n```"
    let body = "第一段\n\n" + fence + "\n\n第二段\n\n" + fence
    for chat in [a, b, c, d] {
      chat.opened = true
      chat.ready = true
      chat.historyReady = true
      chat.lines = [Line(id: "answer", kind: .agent, text: body)]
      model.register(chat)
    }
    a.draft = "写到这里🙂继续"
    b.draft = "另一个草稿"
    model.chat = a
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 680),
      styleMask: .borderless, backing: .buffered, defer: false)
    let host = NSHostingView(rootView: Desk(model: model, index: store))
    model.workspaceWindow = window
    window.contentView = host
    defer {
      window.contentView = nil
      store.stop()
      model.pendingSave?.cancel()
      for chat in model.tabs { chat.close() }
    }
    func code(_ node: NSView) -> [SelectionView] {
      guard !node.isHidden else { return [] }
      if let text = node as? SelectionView { return text.isCode ? [text] : [] }
      return node.subviews.flatMap { code($0) }
    }
    func editor(_ chat: Chat) async throws -> MessageView {
      try await waitFor("active draft in \(chat.id)") {
        host.layoutSubtreeIfNeeded()
        return model.chat === chat && (window.firstResponder as? MessageView)?.chat === chat && code(host).count == 2
      }
      return window.firstResponder as! MessageView
    }
    let input = try await editor(a)
    input.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0),
      replacementRange: NSRange(location: 4, length: 0))
    precondition(input.hasMarkedText() && store.openNotice(b.id))
    let caret = input.selectedRange()
    _ = try await editor(b)
    model.commands.send(.goBack)
    let returned = try await editor(a)
    precondition(!returned.hasMarkedText() && returned.selectedRange() == caret)
    precondition(a.draft == "写到这里中文🙂继续")
    returned.setSelectedRange((a.draft as NSString).range(of: "🙂"))
    precondition(store.openNotice(b.id))
    _ = try await editor(b)
    model.commands.send(.goBack)
    let resumed = try await editor(a)
    resumed.breakUndoCoalescing()
    resumed.insertText("完成", replacementRange: NSRange(location: NSNotFound, length: 0))
    precondition(a.draft == "写到这里中文完成继续" && b.draft == "另一个草稿")
    try await waitFor("typing undo group") { resumed.undoManager?.groupingLevel == 0 }
    precondition(store.openNotice(b.id))
    _ = try await editor(b)
    model.commands.send(.goBack)
    let edited = try await editor(a)
    edited.undoManager?.undo()
    precondition(a.draft == "写到这里中文🙂继续" && b.draft == "另一个草稿")
    print("PASS notice and Back preserve composition, caret, selected replacement and draft undo")

    let range = (code(host)[1].string as NSString).range(of: "中文👩🏻‍💻")
    func select() {
      let view = code(host)[1]
      precondition(window.makeFirstResponder(view))
      view.setSelectedRange(range)
    }
    func checkSelection() async throws {
      try await waitFor("same occurrence in the second fence after Back") {
        host.layoutSubtreeIfNeeded()
        let views = code(host)
        return model.chat === a && views.count == 2 && window.firstResponder === views[1]
          && views[1].selectedRange() == range && views[0].selectedRange().length == 0
      }
    }
    select()
    precondition(store.openNotice(b.id))
    _ = try await editor(b)
    model.commands.send(.goBack)
    try await checkSelection()
    // A number resolves through the sidebar, not DeskNavigation.move.
    // Keep the slot fixed even if opening another tab reorders the list.
    guard let keys = model.numberedSidebar as? SidebarKeys,
      let number = (1...9).first(where: { keys.item($0)?.selected == true })
    else { throw Issue("missing active sidebar shortcut") }
    keys.modifiersChanged(.command)
    precondition(store.openNotice(b.id))
    _ = try await editor(b)
    model.commands.send(.numberedTab(number))
    keys.modifiersChanged([])
    try await checkSelection()
    precondition(Timeline.canResumeFocus(a, in: window) == false)
    print("PASS numbered sidebar return respects reply selection")
    weak var old: SelectionView?
    old = code(host)[1]
    for chat in [b, c, d] {
      precondition(store.openNotice(chat.id))
      _ = try await editor(chat)
    }
    try await waitFor("evicted code block detached") { old?.window == nil }
    for _ in 0..<3 { model.commands.send(.goBack) }
    try await checkSelection()
    precondition(code(host)[1] !== old)
    precondition(store.openNotice(b.id))
    model.commands.send(.goBack)
    await Task.yield()
    try await checkSelection()
    print("PASS exact code selection across warm return, eviction, rapid Back and coalesced navigation")

    precondition(store.openNotice(b.id))
    _ = try await editor(b)
    a.lines = [Line(id: "answer", kind: .agent, text: body.replacingOccurrences(of: "中文", with: "修订"))]
    model.commands.send(.goBack)
    _ = try await editor(a)
    precondition(code(host).allSatisfy { $0.string.contains("修订") && $0.selectedRange().length == 0 })
    print("PASS a same-ID correction invalidates a stale selection")

    select()
    let target = code(host)[1]
    precondition(store.openNotice(b.id))
    _ = try await editor(b)
    let other = NSTextView()
    host.addSubview(other)
    precondition(window.makeFirstResponder(other))
    model.commands.send(.goBack)
    try await waitFor("reactivation with a different text responder") {
      host.layoutSubtreeIfNeeded()
      return model.chat === a && !target.isHiddenOrHasHiddenAncestor
    }
    await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    precondition(window.firstResponder === other && target.selectedRange().length == 0)
    precondition(MessageView.focus(a, in: host) && (window.firstResponder as? MessageView)?.chat === a)
    other.removeFromSuperview()
    precondition(!window.isVisible && !window.isKeyWindow)
    print("PASS a new responder wins over queued restoration and explicit composer focus still works")
  }
}
