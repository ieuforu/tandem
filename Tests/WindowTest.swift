import SwiftUI

// Run inside the offline preview app. The test never calls model.start(),
// never opens a transport and uses only pre-registered synthetic chats.
@MainActor enum WindowTest {
  static func run(_ delegate: Delegate, chat: Chat, feed: FeedScroll, root: URL) async throws {
    let model = delegate.model
    guard let window = delegate.window, let editor = window.firstResponder as? MessageView,
      editor.chat === chat else { throw Issue("no active composer for close test") }
    window.delegate = delegate
    defer { window.delegate = nil }
    delegate.installMenu()
    let original = chat.draft
    chat.running = true
    editor.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0),
      replacementRange: NSRange(location: original.utf16.count, length: 0))
    window.performClose(nil)
    let bytes = try Data(contentsOf: model.storage)
    let saved = try PropertyListDecoder().decode([SavedChat].self, from: bytes)
    guard !window.isVisible, model.workspaceSuspended, !model.workspaceIsFront, !chat.ended, chat.running,
      !editor.hasMarkedText(), chat.draft == original + "中文",
      saved.first(where: { $0.active })?.restoredDraft == chat.draft
    else { throw Issue("closing must commit the IME and keep the running chat") }
    let stamp = feed.stamp
    for chunk in ["窗", "口", "已收起"] {
      chat.event("item/agentMessage/delta", ["threadId": chat.sessionID, "turnId": "bg",
        "itemId": "reply", "delta": chunk], nil)
    }
    for _ in 0..<100 where chat.lines.last?.text != "窗口已收起" {
      try await Task.sleep(for: .milliseconds(10))
    }
    // A late callback from AppKit must not resume the closed workspace.
    feed.resumeDisplay()
    guard chat.lines.last?.text == "窗口已收起", stamp != chat.revision, feed.stamp == stamp
    else { throw Issue("background text was dropped or laid out while closed") }
    chat.changed?("等待审批")
    guard model.alerts[chat.id] != nil else { throw Issue("hidden chat lost its alert") }
    _ = delegate.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
    guard window.isVisible, !model.workspaceSuspended, model.chat === chat, !chat.ended, chat.running,
      feed.stamp == chat.revision, feed.reading == nil,
      editor.string == chat.draft else { throw Issue("Dock reopen lost the active page") }
    print("PASS close saves composition, defers layout, keeps receiving text and catches up on reopen")

    // Drive the delegate directly to avoid hiding the user's other windows.
    let hidden = Notification(name: NSApplication.didHideNotification, object: NSApp)
    let shown = Notification(name: NSApplication.didUnhideNotification, object: NSApp)
    delegate.applicationDidHide(hidden)
    guard model.workspaceSuspended else { throw Issue("hide did not suspend") }
    delegate.applicationDidUnhide(shown)
    guard !model.workspaceSuspended else { throw Issue("unhide did not resume") }
    delegate.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification, object: window))
    guard model.workspaceSuspended else { throw Issue("miniaturize did not suspend") }
    delegate.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: window))
    guard !model.workspaceSuspended, chat.running, editor.string == chat.draft
    else { throw Issue("deminiaturize lost the composer") }
    print("PASS workspace hide and minimize callbacks preserve the running chat")

    func blank(_ path: String) -> Chat {
      let c = Chat(.codex, nil, path)
      c.ready = true
      c.opened = true
      model.register(c)
      return c
    }
    let home = blank(NSHomeDirectory())
    let work = blank(root.path)
    work.draft = "未完成"
    let image = blank(root.path)
    image.photos = [Attachment(data: Data([1]))]
    let spare = blank(root.path)
    spare.ready = false // A second request while the first one is connecting.
    let count = model.tabs.count
    model.newChat(in: root.path)
    model.newChat(in: root.path)
    guard model.chat === spare, work.draft == "未完成", image.photos.count == 1,
      model.tabs.count == count else { throw Issue("project chat replaced a draft") }
    model.newChat(in: "")
    guard model.chat === spare else { throw Issue("invalid workspace changed the current chat") }
    guard let menu = NSApp.mainMenu?.items.compactMap({ $0.submenu }).first(where: { $0.title == "会话" }),
      let item = menu.items.first(where: { $0.keyEquivalent == "n" && $0.keyEquivalentModifierMask == .command }),
      let action = item.action, NSApp.sendAction(action, to: item.target, from: item)
    else { throw Issue("missing New Chat menu action") }
    for _ in 0..<50 where model.chat !== home { try await Task.sleep(for: .milliseconds(10)) }
    guard model.chat === home, model.tabs.count == count, chat.running, chat.draft == original + "中文"
    else { throw Issue("new chat menu did not reuse the empty home conversation") }
    chat.running = false
    print("PASS folder-specific reuse, protected text and image drafts, and the native New Chat menu")

    // Save synchronously before the submit task has a chance to run.
    let waiting = blank(root.path)
    defer { waiting.close() }
    waiting.sessionID = "waiting-for-resume"
    let prompt = "  先检查代码\r\n", next = "继续写 e\u{301}"
    waiting.draft = prompt
    waiting.photos = [Attachment(data: Data([7]))]
    waiting.submit()
    waiting.draft = next
    waiting.photos = [Attachment(data: Data([8]))]
    guard model.save() else { throw Issue("could not save a pending submission") }
    let pending = try PropertyListDecoder().decode([SavedChat].self, from: Data(contentsOf: model.storage))
    guard let saved = pending.first(where: { $0.id == waiting.sessionID }),
      saved.restoredDraft.utf8.elementsEqual((prompt + "\n" + next).utf8),
      saved.images == [Data([7]), Data([8])], waiting.draft == next, waiting.photos.count == 1
    else { throw Issue("save lost a pending prompt or mutated the next draft") }
    print("PASS unsent prompt and new draft saved together without changing the editor")
  }
}
