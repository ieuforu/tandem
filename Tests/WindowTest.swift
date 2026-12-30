import Darwin
import SwiftUI

// Run inside the offline preview app. The test never calls model.start(),
// never opens a transport and uses only pre-registered synthetic chats.
@MainActor enum WindowTest {
  private static func checkDeferredClose(_ root: URL) throws {
    // Exercise the synchronous checks without starting an update, showing
    // a modal alert or asking the test process to terminate.
    let delegate = Delegate()
    let model = delegate.model
    model.storage = root.appendingPathComponent("deferred-quit.plist")
    let chat = Chat(.codex, nil, root.path)
    model.register(chat)
    model.chat = chat
    defer { model.pendingSave?.cancel(); chat.close() }
    func saved() throws -> SavedChat {
      let rows = try PropertyListDecoder().decode([SavedChat].self, from: Data(contentsOf: model.storage))
      guard let row = rows.first(where: { $0.active }) else { throw Issue("Missing final draft") }
      return row
    }

    chat.draft = "安装前"
    guard model.save() else { throw Issue("Missing initial save") }
    chat.draft = "安装期间输入"
    let image = Data([7, 8])
    chat.photos = [Attachment(data: image)]
    chat.running = true
    guard delegate.saveForClose(allowRunning: false) == .taskStarted,
      !chat.ended, chat.running, model.pendingSave == nil,
      try saved().restoredDraft == chat.draft, try saved().images == [image]
    else { throw Issue("Deferred quit lost an edit or interrupted a new task") }

    chat.running = false
    chat.draft += "，最后一次修改"
    let lock = root.appendingPathComponent(".\(model.storage.lastPathComponent).lock")
    let fd = open(lock.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { throw Issue("Missing workspace lock") }
    defer { close(fd) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0,
      delegate.saveForClose(allowRunning: false) == .saveFailed, model.saveError, !chat.ended,
      try saved().restoredDraft == "安装期间输入", flock(fd, LOCK_UN) == 0,
      delegate.saveForClose(allowRunning: false) == nil, !model.saveError,
      try saved().restoredDraft == chat.draft, try saved().images == [image]
    else { throw Issue("Deferred quit ignored a failed save or lost the retry") }
    let background = Chat(.codex, nil, root.path)
    model.register(background)
    defer { background.close() }
    background.enqueueImageImport { preconditionFailure("synchronous quit check ran a queued import") }
    guard let warning = delegate.quitWarning(running: false),
      warning.messageText.contains("图片"), warning.informativeText.contains("⌘W"),
      warning.buttons.first?.title == "取消", warning.buttons.last?.title == "放弃导入并退出",
      delegate.quitWarning(running: true)?.messageText.contains("任务") == true,
      delegate.saveForClose(allowRunning: false) == .importStarted,
      delegate.saveForClose(allowRunning: true) == nil, background.importingImages,
      model.chat === chat, try saved().images == [image]
    else { throw Issue("Deferred quit missed an import in another tab") }
    background.cancelImageImports()
    guard delegate.quitWarning(running: false) == nil, delegate.saveForClose(allowRunning: false) == nil
    else { throw Issue("Cancelled import still prevents quit") }
    print("PASS final quit save, late task, image, competing writer and retry")
  }

  private static func checkNotificationSheets(_ model: Model, window: NSWindow, current: Chat,
    target: Chat, other: Chat) async throws {
    let store = RecentStore()
    store.start(model, network: false)
    store.completionAlerts.owner = store
    defer { store.stop(); model.alerts[target.id] = nil }
    for mode in ["open", "selection", "account", "new turn"] {
      model.focus(current)
      model.alerts[target.id] = "回复完成"
      let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 150),
        styleMask: [.titled], backing: .buffered, defer: false)
      window.beginSheet(sheet, completionHandler: nil)
      for _ in 0..<100 where window.attachedSheet !== sheet { try await Task.sleep(for: .milliseconds(10)) }
      guard window.attachedSheet === sheet else { throw Issue("missing preview sheet") }
      store.completionAlerts.receive(["chat": target.id.uuidString])
      guard !store.openNotice(target.id), model.chat === current, model.alerts[target.id] != nil
      else { throw Issue("notification switched tabs beneath a sheet") }
      switch mode {
      case "selection": model.focus(other); model.focus(current)
      case "account": store.accountDidChange.send()
      case "new turn": target.running = true; target.running = false
      default: break
      }
      window.endSheet(sheet)
      for _ in 0..<150 where window.attachedSheet != nil || (mode == "open" && model.chat !== target) {
        try await Task.sleep(for: .milliseconds(10))
      }
      try await Task.sleep(for: .milliseconds(80))
      guard window.attachedSheet == nil, model.chat === (mode == "open" ? target : current),
        (model.alerts[target.id] == nil) == (mode == "open")
      else { throw Issue("deferred notification ignored a change in " + mode) }
    }
    print("PASS notification waits for sheet dismissal and respects changed selection, login and task")
  }

  static func run(_ delegate: Delegate, chat: Chat, feed: FeedScroll, root: URL) async throws {
    try checkDeferredClose(root)
    let model = delegate.model
    guard let window = delegate.window, let editor = window.firstResponder as? MessageView,
      editor.chat === chat else { throw Issue("no active composer for close test") }
    window.delegate = delegate
    defer { window.delegate = nil }
    delegate.installMenu()
    let original = chat.draft
    chat.running = true
    chat.enqueueImageImport { try? await Task.sleep(for: .seconds(10)) }
    editor.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0),
      replacementRange: NSRange(location: original.utf16.count, length: 0))
    window.performClose(nil)
    let bytes = try Data(contentsOf: model.storage)
    let saved = try PropertyListDecoder().decode([SavedChat].self, from: bytes)
    guard !window.isVisible, model.workspaceSuspended, !model.workspaceIsFront, !chat.ended, chat.running,
      chat.importingImages,
      !editor.hasMarkedText(), chat.draft == original + "中文",
      saved.first(where: { $0.active })?.restoredDraft == chat.draft
    else { throw Issue("closing must commit the IME and keep the running chat and import") }
    chat.cancelImageImports()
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

    guard let project = menu.items.first(where: { $0.keyEquivalent == "t" && $0.keyEquivalentModifierMask == .command }),
      let previous = menu.items.first(where: { $0.keyEquivalent == "{" && $0.keyEquivalentModifierMask == [.command, .shift] }),
      let nextTab = menu.items.first(where: { $0.keyEquivalent == "}" && $0.keyEquivalentModifierMask == [.command, .shift] })
    else { throw Issue("missing project tab shortcuts") }
    func open(_ item: NSMenuItem, expecting target: Chat) throws {
      guard delegate.validateMenuItem(item), let action = item.action,
        NSApp.sendAction(action, to: item.target, from: item), model.chat === target
      else { throw Issue("wrong project tab for " + item.title) }
    }
    spare.ready = true
    model.focus(work)
    func requestProject() throws {
      guard delegate.validateMenuItem(project), let action = project.action,
        NSApp.sendAction(action, to: project.target, from: project), model.projectCheck.pending
      else { throw Issue("project lookup did not start asynchronously") }
    }
    try requestProject()
    model.focus(image)
    model.focus(work)
    guard !model.projectCheck.pending else { throw Issue("selection did not cancel a slow project lookup") }
    try requestProject()
    work.draft += "继续输入"
    for _ in 0..<100 where model.projectCheck.pending { try await Task.sleep(for: .milliseconds(10)) }
    guard !model.projectCheck.pending, model.chat === work, work.draft == "未完成继续输入"
    else { throw Issue("project lookup interrupted a new edit") }
    work.draft = "未完成"
    for _ in 0..<2 {
      try requestProject()
      for _ in 0..<100 where model.projectCheck.pending { try await Task.sleep(for: .milliseconds(10)) }
      guard !model.projectCheck.pending, model.chat === spare else { throw Issue("wrong project tab") }
    }
    try open(previous, expecting: image)
    try open(previous, expecting: work)
    try open(nextTab, expecting: image)
    try open(nextTab, expecting: spare)
    for (symbol, code, target) in [("}", UInt16(30), home), ("{", UInt16(33), spare)] {
      guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, characters: symbol, charactersIgnoringModifiers: symbol, isARepeat: false, keyCode: code),
        NSApp.mainMenu?.performKeyEquivalent(with: key) == true, model.chat === target
      else { throw Issue("shifted bracket did not reach the native menu") }
    }
    guard model.tabs.count == count, work.draft == "未完成", image.photos.map(\.data) == [Data([1])]
    else { throw Issue("project shortcuts replaced a draft or duplicated a blank page") }
    print("PASS Command-T reuses a blank project chat and shifted brackets cycle already open tabs")

    // Simulate launching with the sidebar already hidden. Only a workspace
    // that has never published a mapping falls back to opening order.
    let savedSidebar = model.numberedSidebar
    model.numberedSidebar = nil
    guard let ordered = menu.items.compactMap(\.submenu).first(where: { $0.title == "按编号切换" }),
      let one = ordered.items.first(where: { $0.keyEquivalent == "1" }),
      let two = ordered.items.first(where: { $0.keyEquivalent == "2" }),
      let empty = ordered.items.first(where: { $0.keyEquivalent == "5" }),
      let last = ordered.items.first(where: { $0.keyEquivalent == "9" }),
      !delegate.validateMenuItem(empty), delegate.validateMenuItem(two),
      two.title.contains(String((root.path as NSString).lastPathComponent.prefix(24))),
      model.numberedTab?(1) === home, model.numberedTab?(9) === spare
    else { throw Issue("numbered menu included an old login or unavailable tab") }
    try open(two, expecting: work)
    guard delegate.validateMenuItem(two), two.state == .on else { throw Issue("missing current tab mark") }
    for (key, code, target) in [("1", UInt16(18), home), ("9", UInt16(25), spare)] {
      guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code),
        NSApp.mainMenu?.performKeyEquivalent(with: event) == true, model.chat === target
      else { throw Issue("numbered shortcut missed the requested tab") }
    }
    guard model.tabs.count == count, work.draft == "未完成", image.photos.count == 1 else {
      throw Issue("numbered tab shortcut disturbed a draft")
    }
    model.numberedSidebar = savedSidebar
    print("PASS initial shortcuts use open order and skip retained tabs from another login")

    // The simulated Dock reopen above can leave the test process in the
    // background. Finish activating the workspace before testing focus transfer.
    if !window.isKeyWindow {
      NSApp.activate()
      window.makeKeyAndOrderFront(nil)
      for _ in 0..<250 where !window.isKeyWindow { try await Task.sleep(for: .milliseconds(20)) }
      guard window.isKeyWindow else { throw Issue("preview workspace did not become key") }
    }
    let items = NSApp.mainMenu!.items.compactMap { $0.submenu }.flatMap { $0.items }
    guard let settings = items.first(where: { $0.keyEquivalent == "," }), let settingsAction = settings.action,
      NSApp.sendAction(settingsAction, to: settings.target, from: settings) else { throw Issue("missing settings") }
    for _ in 0..<100 where NSApp.keyWindow == nil || NSApp.keyWindow === window {
      try await Task.sleep(for: .milliseconds(10))
    }
    guard let panel = NSApp.keyWindow, panel !== window else { throw Issue("settings did not become key") }
    model.alerts[spare.id] = "回复完成"
    guard menu.items.filter({ $0.representedObject is Model.Command }).allSatisfy({ !delegate.validateMenuItem($0) }),
      !delegate.validateMenuItem(one), !delegate.validateMenuItem(last),
      NSApp.sendAction(action, to: item.target, from: item), NSApp.keyWindow === panel,
      model.chat === spare, model.alerts[spare.id] != nil
    else { throw Issue("settings command exposed the workspace or acknowledged a hidden chat") }
    guard let show = items.first(where: { $0.keyEquivalent == "0" }), let showAction = show.action,
      NSApp.sendAction(showAction, to: show.target, from: show)
    else { throw Issue("Command-0 did not return to the workspace") }
    for _ in 0..<100 where !window.isKeyWindow { try await Task.sleep(for: .milliseconds(10)) }
    guard window.isKeyWindow else { throw Issue("workspace did not regain focus") }
    panel.orderOut(nil)
    window.orderOut(nil)
    model.alerts[spare.id] = "回复完成"
    try open(nextTab, expecting: home)
    guard window.isVisible, model.alerts[spare.id] != nil else { throw Issue("previous chat was marked read") }
    model.focus(spare)
    print("PASS settings retains focus, explicit return to workspace and unread alerts on hidden tab changes")

    // Finder opens the first directory. The second stays disconnected
    // until selected, even when another open event arrives immediately.
    let second = root.appendingPathComponent("第二个 # 项目", isDirectory: true)
    try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
    for _ in 0..<2 {
      delegate.application(NSApp, open: [root, second, root])
      for _ in 0..<200 where model.incomingFolders != nil {
        try await Task.sleep(for: .milliseconds(10))
      }
      guard model.incomingFolders == nil, model.chat === spare, model.tabs.count == count + 1,
        let other = model.tabs.last, other.cwd == second.path, !other.opened, !other.running,
        other.photos.isEmpty, other.draft.isEmpty, work.draft == "未完成", image.photos.count == 1
      else { throw Issue("Opening folders replaced a draft or connected a background tab") }
    }
    delegate.application(NSApp, open: [root])
    model.focus(home)
    for _ in 0..<200 where model.incomingFolders != nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    guard model.incomingFolders == nil, model.chat === home, model.tabs.count == count + 1
    else { throw Issue("A delayed folder request superseded an explicit selection") }
    print("PASS native folder events, selection during open, reused first page and lazy second project")
    try await checkNotificationSheets(model, window: window, current: home, target: spare, other: work)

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
