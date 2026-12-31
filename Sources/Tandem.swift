import SwiftUI
@preconcurrency import UserNotifications

#if LIVE
  @testable import TandemCore
#endif
@MainActor final class Delegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation, UNUserNotificationCenterDelegate {
  var window: TandemWindow!
  private var preferences: NSWindow?
  private let updates = TandemUpdater()
  private let sampler = SessionSampler()
  private var compaction: ContextCompaction?
  private var closing = false
  private var installing = false
  private var folderQueue = [URL]()
  func application(_ application: NSApplication, open urls: [URL]) {
    guard !closing, !installing, !urls.isEmpty else { return }
    model.projectCheck.cancel()
    folderQueue.append(contentsOf: urls)
    openQueuedFolders()
  }
  func windowDidEndSheet(_ notification: Notification) {
    DispatchQueue.main.async { [weak self] in self?.openQueuedFolders() }
  }
  private func openQueuedFolders() {
    let waiting = model.incomingFolders
    guard !closing, !installing, !folderQueue.isEmpty || waiting != nil,
      let window, window.attachedSheet == nil else { return }
    // A sheet may have appeared while an external drive was responding.
    // Give an unfinished request a new identity so Desk can resume it.
    let selection = folderQueue.isEmpty ? waiting?.selection : model.chat?.id
    let earlier = waiting?.urls ?? []
    // A new Finder action after an explicit selection takes precedence
    // over a slow request made from the previously active conversation.
    let changed = waiting != nil && waiting?.selection != selection
    let urls = changed ? folderQueue + earlier : earlier + folderQueue
    model.incomingFolders = .init(urls: urls, selection: selection)
    folderQueue.removeAll()
    showWorkspace(nil)
  }
  @objc private func showAbout(_ sender: Any?) {
    NSApp.orderFrontStandardAboutPanel(options: updates.aboutOptions)
  }
  @objc private func replayOnboarding(_ notification: Notification) {
    guard !closing, !installing, let window, window.attachedSheet == nil else { return }
    preferences?.orderOut(nil)
    showWorkspace(nil)
    NotificationCenter.default.post(name: Notification.Name("Tandem.showOnboarding"), object: nil)
  }
  @objc private func showWorkspace(_ sender: Any?) {
    guard !closing, !installing, let window else { return }
    if window.isMiniaturized { window.deminiaturize(nil) }
    window.makeKeyAndOrderFront(nil)
    readVisibleChat()
  }
  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    if menuItem.action == #selector(updateAction(_:)) {
      menuItem.title = updates.menuTitle
      return !closing && !installing && !updates.installing
    }
    guard let command = menuItem.representedObject as? Model.Command else { return true }
    if case .numberedTab(let number) = command {
      // A missing sidebar slot must not jump to an unrelated open tab.
      let sidebar = model.numberedSidebar
      let entry = sidebar?.item(number)
      let tab = sidebar == nil ? model.numberedTab?(number) : nil
      let last = sidebar == nil && number == 9
      menuItem.state = (entry?.selected ?? (!last && tab != nil && tab === model.chat)) ? .on : .off
      if last {
        menuItem.title = "最后一个会话"
      } else if let label = entry?.title ?? tab?.title, let cwd = entry?.cwd ?? tab?.cwd {
        let name = label.prefix(40).prefix { !$0.isNewline }
        let folder = (cwd as NSString).lastPathComponent.prefix(24).prefix { !$0.isNewline }
        let title = name.isEmpty ? "新对话" : String(name)
        menuItem.title = "\(number)　" + title + (folder.isEmpty ? "" : " · " + folder)
      } else {
        menuItem.title = "第 \(number) 个会话"
      }
      guard entry != nil || tab != nil else { return false }
    }
    guard !closing, !installing, let window, window.attachedSheet == nil, NSApp.modalWindow == nil,
      NSApp.keyWindow == nil || NSApp.keyWindow === window
    else { return false }
    // A conversation command can remove the active search field. Next
    // and Previous already ignore marked text without changing focus.
    if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor && editor.hasMarkedText() {
      switch command {
      case .findNext, .findPrevious: break
      default: return false
      }
    }
    switch command {
    case .goBack: return model.canGoBack
    case .goForward: return model.canGoForward
    case .newProjectChat, .adjacentTab:
      if case .adjacentTab(let forward) = command { return model.adjacentTab?(forward) != nil }
      guard let chat = model.chat, !chat.ended else { return false }
      return chat.cwd.hasPrefix("/") && !chat.cwd.utf8.contains(0)
    case .inspector(let tab):
      menuItem.state = model.chat?.inspector == tab ? .on : .off
      return model.chat?.ended == false
    case .findInChat, .findNext, .findPrevious:
      return model.chat?.ended == false
    default: return true
    }
  }
  @objc private func performCommand(_ item: NSMenuItem) {
    guard let command = item.representedObject as? Model.Command, validateMenuItem(item) else { return }
    // In the unread filter, opening a row can put a different chat in the
    // same slot before the user releases the digit.
    if case .numberedTab = command, let event = NSApp.currentEvent,
      event.type == .keyDown, event.isARepeat { return }
    switch command {
    case .newChat, .newProjectChat, .chooseFolder, .goBack, .goForward, .adjacentTab, .numberedTab:
      // Raising a hidden window marks its selection as read. Let Desk
      // select the requested conversation before that callback runs.
      model.commands.send(command)
      showWorkspace(nil)
    default:
      showWorkspace(nil)
      model.commands.send(command)
    }
  }
  @objc private func preferencesAction(_ sender: Any?) { show(.general) }
  @objc private func updateAction(_ sender: Any?) {
    guard !closing, !installing, !updates.installing else { return }
    show(.updates)
    if updates.canCheck { updates.check() }
  }
  @objc private func checkIfDue() { updates.automatic() }
  static func makePreferencesWindow() -> NSWindow {
    let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 740, height: 680),
      styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    panel.title = "Tandem 设置"
    PreferencesPane.configure(panel)
    panel.isReleasedWhenClosed = false
    panel.center()
    return panel
  }
  private func show(_ page: PreferencesPane.Page) {
    model.projectCheck.cancel()
    let panel = preferences ?? Self.makePreferencesWindow()
    preferences = panel
    panel.contentView = NSHostingView(rootView: PreferencesPane(page: page,
      updates: updates, sampler: sampler, model: model) { [weak self] in
        guard let self else { return }
        self.preferences?.orderOut(nil)
        self.showWorkspace(nil)
        self.sampler.start(self.window) { [weak self] in
          guard let self, NSApp.isActive else { return }
          self.show(.display)
        }
      })
    panel.makeKeyAndOrderFront(nil)
  }
  let model = Model()
  func applicationWillFinishLaunching(_ notification: Notification) {
    guard Bundle.main.bundleIdentifier == "local.tandem.viewer",
      !CommandLine.arguments.contains("--check") else { return }
    UNUserNotificationCenter.current().delegate = self
  }

  // CompletionAlerts takes over when the workspace appears. Forward even
  // a callback already in flight at the time of the handoff.
  nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse) async {
    guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
      let info = response.notification.request.content.userInfo as? [String: String] else { return }
    await MainActor.run { self.model.launchNotification.send(info) }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    compaction = ContextCompaction(model)
    _ = SharedCodexHost.enabled  // Freeze the connection mode before Settings can change it.
    TandemAppearance.apply(UserDefaults.standard.string(forKey: "Tandem.appearance") ?? "system")
    NotificationCenter.default.addObserver(self, selector: #selector(preferencesAction(_:)),
      name: Notification.Name("Tandem.openSettings"), object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(replayOnboarding(_:)),
      name: Notification.Name("Tandem.replayOnboarding"), object: nil)
    installMenu()
    window = TandemWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1120, height: 720),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
      backing: .buffered, defer: false)
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.titlebarSeparatorStyle = .none
    window.title = "Tandem"
    window.contentMinSize = NSSize(width: 760, height: 480)
    window.isReleasedWhenClosed = false
    model.workspaceWindow = window
    #if LIVE
      Live.shared.start(window, model, updates: updates)
    #else
      window.contentView = NSHostingView(rootView: Desk(model: model))
    #endif
    window.delegate = self
    let frameName = "Tandem.Workspace"
    if !window.setFrameUsingName(frameName) { window.center() }
    window.setFrameAutosaveName(frameName)
    showWorkspace(nil)
    #if LIVE
      if !Live.shared.checking { model.start() }
    #else
      model.start()
    #endif
    if model.workspaceFile.needsBackup {
      let warning = NSAlert()
      warning.messageText = "未能完整载入上次的工作区"
      warning.informativeText = "原文件仍在。保存新会话前，Tandem 会先在同一目录保留一份 workspace.recovery 备份。"
      warning.addButton(withTitle: "继续")
      warning.addButton(withTitle: "在访达中显示")
      if warning.runModal() == .alertSecondButtonReturn {
        NSWorkspace.shared.activateFileViewerSelecting([model.storage])
      }
    }
    openQueuedFolders()
    updates.automatic()
    let timer = Timer(timeInterval: 3600, target: self, selector: #selector(checkIfDue), userInfo: nil, repeats: true)
    timer.tolerance = 300
    RunLoop.main.add(timer, forMode: .default)
    #if DEBUG
      if let dir = ProcessInfo.processInfo.environment["TANDEM_CHECK"] { Task { await check(dir) } }
    #endif
  }
  func installMenu() {
    let menu = NSMenu()
    let appItem = NSMenuItem()
    let sub = NSMenu()
    sub.addItem(withTitle: "关于 Tandem", action: #selector(showAbout(_:)), keyEquivalent: "").target = self
    sub.addItem(.separator())
    sub.addItem(withTitle: "设置…", action: #selector(preferencesAction(_:)), keyEquivalent: ",").target = self
    sub.addItem(withTitle: updates.menuTitle, action: #selector(updateAction(_:)), keyEquivalent: "").target = self
    sub.addItem(.separator())
    sub.addItem(withTitle: "隐藏 Tandem", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
    sub.addItem(
      withTitle: "退出 Tandem", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    appItem.submenu = sub
    menu.addItem(appItem)
    let conversations = NSMenu(title: "会话")
    func add(_ command: Model.Command, _ title: String, _ key: String, shift: Bool = false) {
      let item = conversations.addItem(withTitle: title, action: #selector(performCommand(_:)), keyEquivalent: key)
      item.keyEquivalentModifierMask = shift ? [.command, .shift] : .command
      item.target = self
      item.representedObject = command
    }
    add(.newChat, "新对话", "n")
    add(.newProjectChat, "在当前目录新建对话", "t")
    add(.chooseFolder, "选择文件夹新建对话…", "n", shift: true)
    conversations.addItem(.separator())
    add(.search, "搜索会话…", "k")
    add(.findInChat, "在当前对话中查找…", "f")
    add(.findNext, "查找下一个", "g")
    add(.findPrevious, "查找上一个", "g", shift: true)
    add(.focusComposer, "聚焦消息输入框", "l")
    conversations.addItem(.separator())
    add(.goBack, "后退", "[")
    add(.goForward, "前进", "]")
    // AppKit matches the shifted punctuation in charactersIgnoringModifiers.
    // Keep the unshifted brackets for history navigation.
    add(.adjacentTab(forward: false), "上一个打开的会话", "{", shift: true)
    add(.adjacentTab(forward: true), "下一个打开的会话", "}", shift: true)
    let ordered = NSMenu(title: "按编号切换")
    for number in 1...9 {
      let title = "第 \(number) 个会话"
      let item = ordered.addItem(withTitle: title, action: #selector(performCommand(_:)), keyEquivalent: String(number))
      item.keyEquivalentModifierMask = .command
      item.target = self
      item.representedObject = Model.Command.numberedTab(number)
    }
    let switcher = NSMenuItem(title: ordered.title, action: nil, keyEquivalent: "")
    switcher.submenu = ordered
    conversations.addItem(switcher)
    conversations.addItem(.separator())
    for tab in InspectorTab.allCases {
      let item = conversations.addItem(withTitle: tab.rawValue + "面板",
        action: #selector(performCommand(_:)), keyEquivalent: tab.key)
      item.keyEquivalentModifierMask = [.command, .option]
      item.target = self
      item.representedObject = Model.Command.inspector(tab)
    }
    let conversationItem = NSMenuItem(title: conversations.title, action: nil, keyEquivalent: "")
    conversationItem.submenu = conversations
    menu.addItem(conversationItem)
    let edit = NSMenuItem()
    let editing = NSMenu(title: "编辑")
    editing.addItem(withTitle: "撤销", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
    let redo = editing.addItem(withTitle: "重做", action: NSSelectorFromString("redo:"), keyEquivalent: "z")
    redo.keyEquivalentModifierMask = [.command, .shift]
    editing.addItem(.separator())
    for (title, sel, key) in [
      ("剪切", "cut:", "x"), ("复制", "copy:", "c"), ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a"),
    ] { editing.addItem(withTitle: title, action: NSSelectorFromString(sel), keyEquivalent: key) }
    edit.submenu = editing
    menu.addItem(edit)
    let windows = NSMenu(title: "窗口")
    windows.addItem(withTitle: "显示主窗口", action: #selector(showWorkspace(_:)), keyEquivalent: "0").target = self
    windows.addItem(.separator())
    windows.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
    windows.addItem(withTitle: "缩放", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
    windows.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    let windowItem = NSMenuItem()
    windowItem.submenu = windows
    menu.addItem(windowItem)
    NSApp.mainMenu = menu
    NSApp.windowsMenu = windows
  }
  enum CloseBlocker { case saveFailed, taskStarted, importStarted }
  func saveForClose(allowRunning: Bool) -> CloseBlocker? {
    // MessageView lives in a separate library in a hot-reload build.
    if let editor = window?.firstResponder as? NSTextView, !editor.isFieldEditor, editor.hasMarkedText() {
      editor.unmarkText()
      editor.didChangeText()
    }
    guard model.save() else { return .saveFailed }
    if !allowRunning && model.tabs.contains(where: { $0.running }) { return .taskStarted }
    if !allowRunning && model.tabs.contains(where: { $0.importingImages }) { return .importStarted }
    return nil
  }
  private func saveWorkspace(quitting: Bool, allowRunning: Bool = true) -> Bool {
    guard let blocker = saveForClose(allowRunning: allowRunning) else { return true }
    let a = NSAlert()
    let status = updates.relaunchRequired
      ? "更新已安装，当前版本仍在运行。重新打开 Tandem 后将使用新版本。"
      : "Tandem 仍在运行。"
    switch blocker {
    case .saveFailed:
      a.messageText = quitting ? "草稿保存失败，已取消退出" : "草稿保存失败，已取消关闭窗口"
      a.informativeText = status + "草稿仍在窗口中。请检查磁盘空间和工作区目录的写入权限，确认没有其他实例正在保存，然后重试。"
      a.addButton(withTitle: "返回")
      a.addButton(withTitle: "在访达中显示")
      if a.runModal() == .alertSecondButtonReturn {
        NSWorkspace.shared.activateFileViewerSelecting([model.storage.deletingLastPathComponent()])
      }
    case .taskStarted:
      a.messageText = "有新任务正在执行，已取消退出"
      a.informativeText = status + "请等待任务完成后再退出。"
      a.addButton(withTitle: "返回")
      a.runModal()
    case .importStarted:
      a.messageText = "还有图片正在导入，已取消退出"
      a.informativeText = status + "请等待图片导入完成，或取消导入后再退出。"
      a.addButton(withTitle: "返回")
      a.runModal()
    }
    return false
  }
  private func closeWorkspace() {
    closing = true
    updates.discard()
    sampler.stop()
    preferences?.close()
    model.tabs.forEach { $0.close() }
  }
  func applicationDidBecomeActive(_ notification: Notification) {
    updates.automatic()
    readVisibleChat()
  }
  func applicationDidHide(_ notification: Notification) {
    model.setWorkspaceSuspended(true)
  }
  func applicationDidUnhide(_ notification: Notification) {
    readVisibleChat()
  }
  func windowDidMiniaturize(_ notification: Notification) {
    model.setWorkspaceSuspended(true)
  }
  func windowDidDeminiaturize(_ notification: Notification) {
    readVisibleChat()
  }
  func windowDidBecomeKey(_ notification: Notification) {
    readVisibleChat()
  }
  private func readVisibleChat() {
    guard !closing, let window, window.isVisible, !window.isMiniaturized, !NSApp.isHidden else { return }
    model.setWorkspaceSuspended(false)
    guard model.incomingFolders == nil, !model.projectCheck.pending else { return }
    if model.workspaceIsFront, let c = model.chat {
      model.clearAlert(c)
      c.reconcile()
    }
  }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    guard !closing, !installing else { return false }
    if !flag || window?.isVisible != true || window?.isMiniaturized == true {
      showWorkspace(nil)
      return false
    }
    return true
  }
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    guard sender === window, !closing else { return true }
    guard !installing, sender.attachedSheet == nil, saveWorkspace(quitting: false) else { return false }
    sampler.stop()
    // Keep the shelf, selections and active RPCs alive for Dock reopen.
    sender.orderOut(nil)
    model.setWorkspaceSuspended(true)
    return false
  }
  func quitWarning(running: Bool) -> NSAlert? {
    let importing = model.tabs.contains(where: { $0.importingImages })
    guard running || importing else { return nil }
    let alert = NSAlert()
    if importing {
      alert.messageText = running ? "退出会断开任务连接并取消图片导入" : "图片还在导入，确定退出吗？"
      alert.informativeText = "尚未导入的图片不会保存到草稿。按 ⌘W 可以收起窗口，让导入在后台继续。"
    } else if model.tabs.filter({ $0.running }).allSatisfy({ $0.rpc.shared && !$0.activeTurn.isEmpty }) {
      alert.messageText = "已提交的任务将继续在 Codex 后台运行"
      alert.informativeText = "退出只会断开 Tandem。请保持 Mac 唤醒，等待审批的任务仍需确认。"
    } else {
      alert.messageText = "还有任务执行中，退出会断开连接。"
      alert.informativeText = "只想收起主窗口时，可以按 ⌘W 保留后台任务。"
    }
    alert.addButton(withTitle: "取消")
    alert.addButton(withTitle: importing ? "放弃导入并退出" : "退出")
    return alert
  }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if closing { return .terminateNow }
    if installing { return .terminateLater }
    let running = model.tabs.contains(where: { $0.running })
    if let alert = quitWarning(running: running), alert.runModal() != .alertSecondButtonReturn {
      return .terminateCancel
    }
    guard saveWorkspace(quitting: true) else { return .terminateCancel }
    guard !running, updates.beginInstallation() else {
      closeWorkspace()
      return .terminateNow
    }
    // Only discard confirmed imports after saving. A new import during
    // installation is protected by the final saveForClose check.
    model.tabs.forEach { $0.cancelImageImports() }
    let manual = updates.installRequested
    installing = true
    Task { @MainActor in
      var proceed = true
      do { try await updates.finish() } catch {
        let alert = NSAlert(error: error)
        alert.informativeText = manual ? "当前版本将保持打开。" : "本次将跳过更新，保存草稿后再尝试退出。"
        alert.runModal()
        proceed = !manual
      }
      // The editor, attachments and running turns can change while the
      // installer is working. Do not yield between the final save and close.
      let quit = proceed && saveWorkspace(quitting: true, allowRunning: false)
      installing = false
      if quit { closeWorkspace() }
      sender.reply(toApplicationShouldTerminate: quit)
      if proceed && !quit { showWorkspace(nil) }
    }
    return .terminateLater
  }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
  #if DEBUG
    func check(_ dir: String) async {
      let view = window.contentView!
      func capture(_ name: String) {
        view.layoutSubtreeIfNeeded()
        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: rep)
        try! rep.representation(using: .png, properties: [:])!.write(
          to: URL(fileURLWithPath: dir + "/" + name + ".png"))
      }
      try? await Task.sleep(for: .milliseconds(400))
      capture("codex")
      do {
        for engine in Engine.allCases {
          let response: [String: Any] =
            engine == .agy
            ? [
              "sessions": [
                [
                  "sessionId": "demo", "title": "示例 · 流式渲染", "cwd": "/Demo/Workspace",
                  "updatedAt": "2026-12-25T01:23:00Z",
                ]
              ]
            ]
            : [
              "data": [
                [
                  "id": "demo", "preview": "示例 · 流式渲染", "cwd": "/Demo/Workspace",
                  "updatedAt": 1_798_161_780,
                ]
              ]
            ]
          let items = try Bridge.parse(engine, reply: response)
          guard items.count == 1, items.first?.id == "demo", items.first?.updated != nil else {
            exit(4)
          }
          model.snapshots[engine] = Snapshot(info: "fixture", canList: true, sessions: items)
        }
      } catch { exit(5) }
      let items = model.snapshots[.codex]!.sessions!
      for (q, count) in [("流式", 1), ("workspace", 1), ("not-a-match", 0), ("", 1)] {
        guard
          items.filter({
            q.isEmpty || $0.title.localizedCaseInsensitiveContains(q)
              || $0.cwd.localizedCaseInsensitiveContains(q)
          }).count == count
        else { exit(6) }
      }
      print("fixture parsing + search OK")
      try? await Task.sleep(for: .milliseconds(350))
      capture("fixture")
      model.selected = .codex
      let sim = Chat(
        .codex, Session(id: "ui-fixture", title: "Tandem · 会话测试", cwd: dir, updated: nil), dir)
      model.chat = sim
      sim.lines = [
        Line(kind: .user, text: "怎么在 Swift 里显示一段消息？"),
        Line(kind: .tool, text: "swift --version", label: "终端 · completed"),
        Line(
          kind: .agent,
          text:
            "## 显示消息\n使用 **Text** 可以展示字符串，开启 `textSelection` 后就能复制。\n```swift\nlet message = \"Hello, Tandem\"\nText(message).textSelection(.enabled)\n```"
        ),
      ]
      try? await Task.sleep(for: .milliseconds(500))
      let probe = Chat(.codex, nil, dir)
      await probe.open()
      print("config", probe.selected, probe.effort, probe.choice?.levels ?? [])
      sim.choices = probe.choices
      sim.select(probe.selected, preferred: probe.effort)
      probe.close()
      guard let editor = window.firstResponder as? MessageView else {
        print("no focus")
        exit(9)
      }
      let board = NSPasteboard.withUniqueName()
      board.writeObjects([NSImage(contentsOfFile: dir + "/fixture.png")!])
      guard editor.attach(board), sim.photos.count == 1,
        sim.payload("", sim.photos).first?.str("url").hasPrefix("data:image/png;base64,") == true
      else { exit(10) }
      board.releaseGlobally()
      var sent = false
      editor.send = { sent = true }
      for flags: NSEvent.ModifierFlags in [.shift, []] {
        editor.keyDown(
          with: NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!)
        guard sent == flags.isEmpty, sim.draft == "\n" else { exit(11) }
      }
      sim.draft = "这张图里有什么？"
      try? await Task.sleep(for: .milliseconds(400))
      capture("chat")
      sim.running = true
      sim.event(
        "item/commandExecution/requestApproval",
        ["command": "swift --version", "threadId": sim.sessionID], 123)
      guard sim.requests.count == 1 else { exit(7) }
      try? await Task.sleep(for: .milliseconds(250))
      capture("approval")
      sim.respond(sim.requests[0], allow: false)
      sim.stop()
      sim.event(
        "turn/completed", ["turn": ["status": "interrupted"], "threadId": sim.sessionID], nil)
      guard sim.requests.isEmpty && !sim.running && !sim.stopping else { exit(8) }
      sim.close()
      print("chat render, approval and interrupt state OK")
      NSApp.terminate(nil)
    }
  #endif
}
#if !WINDOW_TEST
@main struct Main {
  @MainActor static func main() {
    signal(SIGPIPE, SIG_IGN)
    let app = NSApplication.shared
    let delegate = Delegate()
    app.setActivationPolicy(.regular)
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
  }
}
#endif
