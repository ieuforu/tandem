import SwiftUI

// Render the same Desk and native text views as the app, using synthetic data only.
@main struct PreviewTest {
  @MainActor static func main() {
    let app = NSApplication.shared
    // The full suite closes and reopens the last window, then checks key
    // equivalents and sheet dismissal. An accessory can lose activation
    // when the last window closes. Match the host for those checks.
    let focusedPreview = CommandLine.arguments.dropFirst(2).contains { $0.hasPrefix("--") }
    app.setActivationPolicy(focusedPreview ? .accessory : .regular)
    Task { @MainActor in
      do { try await run(); exit(0) }
      catch { print("FAIL", error.localizedDescription); exit(1) }
    }
    app.run()
  }
  @MainActor static func run() async throws {
    let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let delegate = Delegate()
    let model = delegate.model
    model.storage = root.appendingPathComponent("fixture.plist")
    let titles = ["整理本周的开发进展", "导出项目的更新记录", "检查同步逻辑", "配置新的工作区", "优化列表滚动", "整理快捷键"]
    let rows = titles.enumerated().map { i, title in
      Session(id: "fixture-\(i)", title: title, cwd: i == 5 ? "/Demo/Projects/Notes" : "/Demo/Projects/Tandem",
        updated: Date().addingTimeInterval(-Double(i * i * 3600 + 60)))
    }
    model.snapshots[.codex] = Snapshot(info: "fixture", canList: true, sessions: rows)
    let window = TandemWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 780),
      styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    window.titlebarAppearsTransparent = true
    delegate.window = window
    model.workspaceWindow = window
    window.titleVisibility = .hidden
    window.titlebarSeparatorStyle = .none
    window.appearance = NSAppearance(named: .aqua)
    let store = RecentStore()
    let domain = "Tandem.GlassTest." + UUID().uuidString
    let defaults = UserDefaults(suiteName: domain)!
    defer { defaults.removePersistentDomain(forName: domain) }
    let layout = SidebarLayout()
    let host = NSHostingView(rootView: Desk(model: model, index: store, projectLayout: layout).defaultAppStorage(defaults))
    window.contentView = host
    window.makeKeyAndOrderFront(nil)
    NSApp.activate()
    func wait(_ reason: String, until ready: () -> Bool) async throws {
      for _ in 0..<200 {
        host.layoutSubtreeIfNeeded()
        if ready() { return }
        try await Task.sleep(for: .milliseconds(20))
      }
      throw Issue("Preview timed out: " + reason)
    }
    func capture(_ name: String) async throws {
      try await Task.sleep(for: .milliseconds(450))
      host.layoutSubtreeIfNeeded()
      host.displayIfNeeded()
      let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
      host.cacheDisplay(in: host.bounds, to: rep)
      let data = rep.representation(using: .png, properties: [:])!
      try data.write(to: root.appendingPathComponent("\(name).png"))
      print("Rendered", name, host.bounds.size)
    }
    try await capture("home")
    let chat = Chat(.codex, rows[0], rows[0].cwd)
    chat.ready = true
    chat.opened = true
    chat.selected = "Codex"
    chat.effort = "high"
    chat.lines = [
      Line(id: "u", kind: .user, text: "整理一下这周的进展，再给我一个复测命令。"),
      Line(id: "a", kind: .agent, text: """
        ## 本周进展
        完成了 **会话恢复** 和 **流式渲染** 的改进。切换会话后，草稿和阅读位置都会保留。

        | 模块 | 验收重点 |
        | --- | --- |
        | 会话列表 | 搜索和切换 |
        | 消息区 | 滚动和选区 |

        在项目根目录运行下面的命令，可以复测回到最新消息的表现。
        ```bash
        bash Tests/motion.sh --returns
        ```
        """)
    ]
    model.register(chat)
    model.chat = chat
    let progress = chat.lines
    func visibleRow(_ view: NSView, _ id: UUID) -> NSView? {
      guard !view.isHiddenOrHasHiddenAncestor else { return nil }
      if view.identifier?.rawValue == "Tandem.Tab.\(id)", view.visibleRect.height > 20 { return view }
      for child in view.subviews { if let row = visibleRow(child, id) { return row } }
      return nil
    }
    let sibling = RecentEntry(Session(id: "other", title: "另一目录", cwd: "/Demo/Other/Tandem"))
    let projects = SidebarProject.groups(local: [], recents: [RecentEntry(rows[0]), sibling, RecentEntry(rows[1])],
      opened: [rows[0].id: chat])
    guard projects.count == 2, projects[0].title != projects[1].title,
      projects[0].items.map({ $0.entry.id }) == [rows[0].id, rows[1].id], projects[0].items.first?.tab === chat
    else { throw Issue("Sidebar grouped distinct paths or lost recency") }
    try checkProjectOrder(projects, defaults: defaults)
    try await capture("chat")
    try await wait("attached project row") { visibleRow(host, chat.id) != nil }
    if CommandLine.arguments.contains("--shortcuts") {
      delegate.installMenu()
      guard let conversations = NSApp.mainMenu?.items.compactMap(\.submenu).first(where: { $0.title == "会话" }),
        let one = conversations.items.compactMap(\.submenu).flatMap(\.items).first(where: {
          if case .numberedTab(1)? = $0.representedObject as? Model.Command { return true }
          return false
        }), let three = one.menu?.items.first(where: { $0.keyEquivalent == "3" })
      else { throw Issue("Missing numbered conversation menu") }
      func opened(_ row: Session) -> Chat {
        let tab = Chat(.codex, row, row.cwd)
        tab.opened = true
        tab.ready = true
        model.register(tab)
        return tab
      }
      let pinned = opened(rows[1]), notes = opened(rows.last!)
      store.pins = [pinned.sessionID]
      chat.draft = "保留草稿"
      func key(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags, _ code: UInt16, _ text: String = "") -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
          isARepeat: false, keyCode: code)!
      }
      func select(_ number: Int) -> Bool {
        NSApp.mainMenu?.performKeyEquivalent(with: key(.keyDown, .command, UInt16(17 + number), String(number))) == true
      }
      try await wait("pinned shortcut") { model.numberedSidebar?.item(1)?.title == pinned.title }
      NSApp.sendEvent(key(.flagsChanged, .command, 55))
      try await capture("shortcuts")
      NSApp.sendEvent(key(.flagsChanged, [], 55))
      try await capture("shortcuts-off")
      // Keep focus() from reconciling synthetic sessions against a live transport.
      for tab in model.tabs { tab.loadingOlder = true }
      guard delegate.validateMenuItem(one), one.title.contains(rows[1].title), model.tabs.count == 3,
        select(1), model.chat === pinned, select(2), model.chat === chat,
        select(3), let recent = model.chat, recent.sessionID == rows[2].id
      else { throw Issue("Command-digits missed the pinned, active or unopened row") }
      // Complete the offline preview before choose()'s deferred connection.
      recent.opened = true
      recent.ready = true
      recent.loadingOlder = true
      try await wait("opened recent row") { visibleRow(host, recent.id) != nil }
      layout.change(nil) { $0.toggle(SidebarProject.key(rows[0].cwd)) }
      try await wait("folded shortcut rows") { visibleRow(host, recent.id) == nil && !delegate.validateMenuItem(three) }
      _ = select(3)
      guard model.chat === recent, select(2), model.chat === notes, select(1), model.chat === pinned,
        model.tabs.count == 4, chat.draft == "保留草稿"
      else { throw Issue("Collapsed shortcuts fell through to open tabs, duplicated a chat or lost the draft") }
      model.focus(chat)
      try await wait("expanded project") { model.numberedSidebar?.item(2)?.title == chat.title }
      model.commands.send(.search)
      try await wait("search field") { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
      (window.firstResponder as? NSTextView)?.insertText("无匹配项", replacementRange: NSRange(location: 0, length: 0))
      try await wait("search query") { store.query == "无匹配项" }
      guard delegate.validateMenuItem(one), one.title.contains(pinned.title), select(1), model.chat === pinned,
        chat.draft == "保留草稿", model.tabs.count == 4 else { throw Issue("Search changed sidebar shortcuts") }
      try await wait("sidebar shortcuts back") { store.query.isEmpty && visibleRow(host, pinned.id) != nil }
      defaults.set(-1, forKey: "Tandem.recents.visibility")
      try await wait("hidden sidebar") { visibleRow(host, pinned.id) == nil }
      guard select(2), model.chat === chat, select(1), model.chat === pinned
      else { throw Issue("Hidden sidebar changed the last visible order") }
      defaults.set(SidebarStyle.floating.rawValue, forKey: SidebarStyle.key)
      defaults.set(1, forKey: "Tandem.recents.visibility")
      window.appearance = NSAppearance(named: .darkAqua)
      try await wait("floating sidebar") {
        visibleRow(host, pinned.id) != nil && model.numberedSidebar?.item(1)?.title == pinned.title
      }
      NSApp.sendEvent(key(.flagsChanged, .command, 55))
      try await capture("shortcuts-floating")
      NSApp.sendEvent(key(.flagsChanged, [], 55))
      guard select(2), model.chat === chat else { throw Issue("Floating sidebar missed the second row") }
      print("PASS numbered shortcuts, pins, folds, unopened recent, empty slot, draft, search, hidden and floating sidebar")
      return
    }
    if CommandLine.arguments.contains("--composer") {
      guard let editor = window.firstResponder as? MessageView, editor.chat === chat,
        let scroll = editor.enclosingScrollView, let font = editor.font
      else { throw Issue("Missing composer") }
      let cap = 6 * NSLayoutManager().defaultLineHeight(for: font)
      let text = String(repeating: "我刚粘贴了一段文字 👩🏾‍💻 test\n", count: 3_200) + "文本结束"
      editor.insertText(text, replacementRange: editor.selectedRange())
      for width: CGFloat in [1120, 740, 1120] {
        window.setContentSize(CGSize(width: width, height: 780))
        try await wait("six-line viewport after resize") {
          abs(scroll.bounds.height - cap) < 1 && scroll.documentVisibleRect.maxY >= editor.bounds.maxY - 2
        }
        guard editor.string.utf8.elementsEqual(text.utf8), chat.draft.utf8.elementsEqual(text.utf8),
          editor.selectedRange() == NSRange(location: text.utf16.count, length: 0)
        else { throw Issue("Long text or caret truncated") }
        if width == 740 { try await capture("long-draft") }
      }
      editor.insertText("短消息", replacementRange: NSRange(location: 0, length: text.utf16.count))
      try await wait("shrink composer") { scroll.bounds.height < cap && chat.draft == "短消息" }
      print("PASS native long paste, six-row limit, caret and intact draft through reflow and shrink")
      return
    }
    if CommandLine.arguments.contains("--catch-up") {
      chat.lines = [
        Line(id: "past/q", kind: .user, text: "上次提问"),
        Line(id: "past/a", kind: .agent, text: "上次答复"),
        Line(id: "now/q", kind: .user, text: "帮我看看滚动位置调整后的效果"),
        Line(id: "now/tool", kind: .tool, text: "hidden command", label: "终端 · completed",
          activity: ToolActivity(kind: .shell, state: .done)),
        Line(id: "now/a", kind: .agent, text: "缩窄窗口后，之前读到的文字还在同一行。下一步检查连续调整字号时的位置。"),
        Line(id: "now/browser", kind: .agent, text: "::browser-complete{title=\"Checked reading position\"}")
      ]
      chat.lastStatus = "completed"
      let recap = ConversationRecap(chat.lines)
      precondition(recap.question == chat.lines[2].text && recap.answer == chat.lines[4].text && recap.commands == 1)
      precondition(ConversationRecap(chat.lines + [Line(id: "third/q", kind: .user, text: "新问题")]).answer.isEmpty)
      precondition(ConversationRecap(chat.lines + [Line(id: "third/a", kind: .agent, text: "新回答")]).question.isEmpty)
      precondition(ConversationRecap(chat.lines, currentTurn: "third").answer.isEmpty)
      precondition(ConversationRecap.excerpt(String(repeating: "你好", count: 2000), limit: 12).count == 13)
      chat.draft = "保留草稿"
      let waiting = rows[1...2].map { session in
        let tab = Chat(.codex, session, session.cwd)
        tab.ready = true
        tab.opened = true
        tab.running = true
        tab.requests = [Consent(key: 1, title: "等待确认", detail: "检查改动", yes: [:], no: [:])]
        model.register(tab)
        return tab
      }
      try await capture("requests")
      let previous = NSApp.windows.filter(\.isVisible)
      press(window, at: NSPoint(x: host.bounds.width - 192, y: host.bounds.height - 26))
      func popover() -> NSWindow? {
        NSApp.windows.first { $0.isVisible && !previous.contains($0) && $0.frame.width > 300 }
      }
      try await wait("recap popover") { popover() != nil }
      try await Task.sleep(for: .milliseconds(350))
      guard let panel = popover(), let card = panel.contentView else { throw Issue("Missing recap") }
      card.layoutSubtreeIfNeeded()
      let rep = card.bitmapImageRepForCachingDisplay(in: card.bounds)!
      card.cacheDisplay(in: card.bounds, to: rep)
      try rep.representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent("recap.png"))
      press(panel, at: card.convert(NSPoint(x: card.bounds.maxX - 82,
        y: card.isFlipped ? card.bounds.maxY - 43 : 43), to: nil))
      try await wait("back to latest") { popover() == nil }
      for target in [waiting[0], waiting[1], waiting[0]] {
        try await Task.sleep(for: .milliseconds(150))
        press(window, at: NSPoint(x: 68, y: host.bounds.height - 103))
        try await wait("next unresolved request") { model.chat === target }
      }
      precondition(waiting.allSatisfy { $0.requests.count == 1 } && chat.draft == "保留草稿")
      precondition(WaitingChats.next(waiting, selected: nil, archiving: waiting[0].sessionID)?.count == 1)
      waiting[1].requests = []
      waiting[0].ended = true
      precondition(WaitingChats.next(waiting, selected: nil, archiving: nil) == nil)
      print("PASS live recap, pending request navigation, wraparound, draft and approval isolation")

      let distant = (0..<90).map { i in
        Session(id: "pending-list-\(i)", title: "会话 \(i)", cwd: root.path)
      }
      store.rows = distant.map { RecentEntry($0) }
      let near = Chat(.codex, distant[0], root.path)
      near.ready = true
      near.opened = true
      model.register(near)
      model.chat = near
      let far = Chat(.codex, distant.last!, root.path)
      far.ready = true
      far.opened = true
      far.running = true
      far.activeTurn = "waiting"
      far.lines = (0..<1024).map { i in
        Line(id: "previous-\(i)/q", kind: .user, text: "历史消息 \(i)")
      }
      far.lines.append(Line(id: "waiting/a", kind: .agent, text: "正在回复"))
      far.requests = [Consent(key: 1, title: "等待确认", detail: "检查改动", yes: [:], no: [:])]
      model.register(far)
      try await wait("new sidebar rows") { visibleRow(host, near.id) != nil }
      model.chat = far
      try await wait("distant pending row") { visibleRow(host, far.id) != nil }
      try await Task.sleep(for: .milliseconds(300))
      guard let scroll = visibleRow(host, far.id)?.enclosingScrollView, let document = scroll.documentView
      else { throw Issue("Missing pending row's sidebar scroll view") }
      let clip = scroll.contentView
      let top = document.isFlipped ? document.bounds.minY : document.bounds.maxY - clip.bounds.height
      clip.scroll(to: NSPoint(x: clip.bounds.minX, y: top))
      scroll.reflectScrolledClipView(clip)
      try await wait("distant pending row scrolled away") { visibleRow(host, near.id) != nil && visibleRow(host, far.id) == nil }
      try await Task.sleep(for: .milliseconds(150))
      guard visibleRow(host, far.id) == nil else { throw Issue("native scroll was not retained before any update") }
      store.rows[0].title = "后台更新"
      for _ in 0..<12 {
        far.event("item/agentMessage/delta", ["threadId": far.sessionID, "turnId": "waiting",
          "itemId": "a", "delta": "。"], nil)
        far.flushText()
      }
      try await Task.sleep(for: .milliseconds(150))
      guard far.lines.last?.text == "正在回复" + String(repeating: "。", count: 12) else {
        throw Issue("fixture did not append streaming deltas: \(far.lines.last?.text ?? "")")
      }
      guard visibleRow(host, far.id) == nil else { throw Issue("streaming or refresh changed the manually scrolled sidebar") }
      press(window, at: NSPoint(x: 68, y: host.bounds.height - 103))
      try await wait("show the selected pending request") { visibleRow(host, far.id) != nil }
      guard model.chat === far, far.requests.count == 1, chat.draft == "保留草稿"
      else { throw Issue("request navigation changed the approval or draft") }
      print("PASS a long sidebar keeps its scroll position during streaming and reveals the selected pending request on click")
      return
    }
    for hidden in [true, false] {
      press(window, at: NSPoint(x: 64, y: host.bounds.height - 109))
      try await wait("toggle project") { (visibleRow(host, chat.id) == nil) == hidden }
      guard model.chat === chat else { throw Issue("Folding a project switched chats") }
    }
    print("PASS attached project grouping and collapse")
    if CommandLine.arguments.contains("--projects") {
      let first = SidebarProject.key(rows[0].cwd), second = SidebarProject.key(rows.last!.cwd)
      func top() -> CGFloat {
        guard let row = visibleRow(host, chat.id) else { return -1 }
        return row.convert(row.bounds, to: host).minY
      }
      let initial = top()
      chat.draft = "保留项目草稿"
      layout.change(nil) { _ = $0.move(first, to: second, in: [first, second]) }
      try await wait("project reordered") { top() > 0 && abs(top() - initial) > 40 }
      try await capture("project-order")
      layout.change(nil) { _ = $0.move(first, to: second, in: [second, first]) }
      try await wait("project returned") { abs(top() - initial) < 1 }
      guard model.chat === chat, chat.draft == "保留项目草稿" else { throw Issue("Move replaced a draft") }
      print("PASS native project reorder, selection and draft")
      return
    }
    window.appearance = NSAppearance(named: .darkAqua)
    try await capture("dark")
    if #available(macOS 26, *) {
      let panel = Delegate.makePreferencesWindow()
      panel.alphaValue = 0
      panel.ignoresMouseEvents = true
      panel.orderFront(nil)
      defer { panel.orderOut(nil) }
      guard let editor = window.firstResponder as? MessageView else { throw Issue("No editor for glass check") }
      let draft = chat.draft
      editor.setMarkedText("切换材质", selectedRange: NSRange(location: 4, length: 0),
        replacementRange: NSRange(location: draft.utf16.count, length: 0))
      let markedDraft = chat.draft
      defer {
        editor.unmarkText()
        chat.draft = draft
      }
      try await checkGlass(PreferencesPane(page: .appearance, updates: TandemUpdater(), sampler: SessionSampler(),
        model: model, startSample: {}), in: panel, defaults: defaults) { liquid, style in
        guard window.firstResponder === editor, editor.hasMarkedText(), editor.string == draft + "切换材质",
          chat.draft == markedDraft, model.chat === chat else {
          throw Issue("Material switch reset the composer")
        }
        if style == .floating {
          try await capture(liquid ? "floating" : "floating-frosted")
        } else if !liquid {
          try await capture("frosted-dark")
          window.appearance = NSAppearance(named: .aqua)
          try await capture("frosted")
          window.appearance = NSAppearance(named: .darkAqua)
        }
      }
    }
    func checkSidebarScroll() async throws {
      // Select from outside the sidebar, first off the bottom of the
      // recent list and then back to a local draft above the viewport.
      guard let local = model.chat else { throw Issue("missing local project tab") }
      // Keep the long list in the selected draft's group, as in --sidebar.
      // The full suite also has earlier groups left by the account-switch test.
      let distant = (0..<90).map { i in
        Session(id: "long-list-\(i)", title: "会话 \(i)", cwd: local.projectDirectory)
      }
      store.rows = distant.map { RecentEntry($0) }
      let far = Chat(.codex, distant.last!, local.projectDirectory)
      far.opened = true
      far.ready = true
      model.register(far)
      try await wait("initial project row") { visibleRow(host, local.id) != nil }
      model.chat = far
      try await wait("distant selected row") { visibleRow(host, far.id) != nil }
      // Deliver input to the fixture only. Mutating the clip bounds directly
      // can be overwritten by a pending SwiftUI scrollTo even without a refresh.
      guard let scroll = visibleRow(host, far.id)?.enclosingScrollView else { throw Issue("Missing sidebar scroll view") }
      var origins = [scroll.contentView.bounds.minY]
      for i in 0...8 {
        let delta: Int32 = i == 8 ? 0 : 480
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
          wheel1: delta, wheel2: 0, wheel3: 0) else { throw Issue("Missing wheel event") }
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: i == 0 ? 1 : i == 8 ? 4 : 2)
        guard let wheel = NSEvent(cgEvent: event) else { throw Issue("Invalid wheel event") }
        scroll.scrollWheel(with: wheel)
        try await Task.sleep(for: .milliseconds(16))
        origins.append(scroll.contentView.bounds.minY)
      }
      do {
        try await wait("manual sidebar scroll") { visibleRow(host, local.id) != nil }
      } catch {
        print("sidebar wheel clip origins", origins, "final", scroll.contentView.bounds.minY,
          "responsive", type(of: scroll).isCompatibleWithResponsiveScrolling)
        throw error
      }
      store.rows[0].title = "后台更新"
      try await Task.sleep(for: .milliseconds(150))
      guard visibleRow(host, local.id) != nil else { throw Issue("refresh reset manual sidebar scroll") }
      model.chat = local
      try await wait("local project row") { visibleRow(host, local.id) != nil }
      print("PASS sidebar follows tab changes across a long list and respects manual scroll")
      for (term, target) in [("glass", PreferencesPane.Page.appearance), ("贴边", .appearance),
                             ("悬浮", .appearance), ("磨砂", .appearance), ("字号", .appearance), ("归档", .reading),
                             ("采样", .display), ("压缩", .display), ("上下文", .display), ("GitHub", .updates)] {
        guard PreferencesPane.Page.allCases.filter({ $0.matches(term) }) == [target] else {
          throw Issue("Wrong settings search result for " + term)
        }
      }
    }
    if CommandLine.arguments.contains("--sidebar") {
      let local = Chat(.codex, nil, root.path)
      local.opened = true
      local.ready = true
      model.register(local)
      model.chat = local
      try await checkSidebarScroll()
      return
    }
    window.setContentSize(NSSize(width: 780, height: 636))
    chat.running = true
    chat.activeTurn = "t"
    chat.lines.append(Line(id: "t/live", kind: .agent, text: "正在检查最新的滚动测试结果。"))
    try await capture("compact")
    precondition(chat.lines.count == 3 && model.chat === chat)
    let agent: JSON = [
      "type": "subAgentActivity", "id": "result", "agentPath": "/root/scroll",
      "agentThreadId": "fixture-child", "kind": "completed",
    ]
    chat.event("item/completed", ["threadId": chat.sessionID, "turnId": "t", "item": agent], nil)
    let question: JSON = [
      "header": "测试范围", "id": "scope", "question": "还需要复测哪些场景？", "isOther": true,
      "options": [
        ["label": "长对话", "description": "检查滚动、选区和回到最新消息"],
        ["label": "全部场景", "description": "同时验证恢复、搜索和图片预览"],
      ],
    ]
    let note: JSON = [
      "header": "演示环境", "id": "note", "question": "本次复测使用哪个演示账号？",
      "isSecret": true, "options": NSNull(),
    ]
    chat.event("item/tool/requestUserInput", ["threadId": chat.sessionID, "turnId": "t",
      "itemId": "scope", "isBlocking": true, "questions": [question, note]], "ask")
    precondition(ReplyState.current(chat) == .question && chat.requests.count == 1)
    let pending = chat.requests[0]
    let form = pending.form!
    precondition(chat.presentsRequest(pending))
    form.answers["scope"] = .option("长对话")
    precondition(form.unanswered.map(\.id) == ["note"] && form.result == nil)
    try await capture("questions")
    // The cached page can still be visible until the next AppKit layout.
    model.chat = nil
    precondition(!chat.presentsRequest(pending) && form.active)
    let originalDraft = chat.draft
    MessageTools.insertInDraft(Line(kind: .agent, text: "迟到的引用"), quoted: true, chat: chat)
    precondition(chat.draft == originalDraft)
    model.chat = chat
    precondition(chat.presentsRequest(pending) && form.unanswered.count == 1)
    chat.event("serverRequest/resolved", ["threadId": chat.sessionID, "requestId": "ask"], nil)
    precondition(!chat.presentsRequest(pending) && !form.active && form.answers.isEmpty)
    precondition(chat.requests.isEmpty && ReplyState.current(chat) == .working)
    window.setContentSize(NSSize(width: 1024, height: 670))
    window.appearance = NSAppearance(named: .aqua)
    let steps = [
      ["step": "检查历史消息分页", "status": "completed"],
      ["step": "复测长对话里的选区和搜索跳转", "status": "inProgress"],
      ["step": "汇总滚动测试结果", "status": "pending"],
    ]
    chat.event("turn/plan/updated", ["threadId": chat.sessionID, "turnId": "t",
      "explanation": "优先复测日常阅读场景。", "plan": steps], nil)
    chat.inspector = .activity
    try await capture("plan")
    precondition(chat.turnPlan?.completed == 1 && chat.turnPlan?.steps.count == 3)
    let patch = "diff --git a/Test.swift b/Test.swift\n@@ -1 +1 @@\n-old\n+new\n"
    chat.event("turn/diff/updated", ["threadId": chat.sessionID, "turnId": "t", "diff": patch], nil)
    chat.inspector = .diff
    try await capture("turn-diff")
    precondition(chat.turnDiff.text == patch)
    chat.inspector = nil
    chat.event("turn/completed", ["threadId": chat.sessionID, "turn": ["id": "t", "status": "completed"]], nil)
    precondition(chat.turnPlan == nil && chat.turnDiff.text == patch)
    chat.lines = [
      Line(id: "u2", kind: .user, text: "用 Swift 统计一下这周的任务进度。"),
      Line(id: "a2", kind: .agent, text: """
        用 `filter` 筛出已完成的任务，再统计总数。

        ```swift
        struct TaskItem {
            let title: String
            let done: Bool
        }

        let tasks = [
            TaskItem(title: "检查会话切换", done: true),
            TaskItem(title: "检查滚动位置", done: false)
        ]
        let completed = tasks.filter { $0.done }
        print(completed.count, "/", tasks.count)
        ```

        这组数据的输出是 **1 / 2**。
        """)
    ]
    try await capture("code")
    func numbered(_ view: NSView) -> SelectionView? {
      if view.isHidden { return nil }
      if let code = view as? SelectionView, code.codeGutter > 0 { return code }
      for child in view.subviews { if let code = numbered(child) { return code } }
      return nil
    }
    // Positions alone cannot prove that the margin survived NSTextView clipping.
    guard let code = numbered(host), code.codeLineStarts.count == 11,
      let pixels = code.bitmapImageRepForCachingDisplay(in: code.bounds) else {
      throw Issue("missing numbered code document")
    }
    code.cacheDisplay(in: code.bounds, to: pixels)
    let width = Int((code.codeGutter - 10) * CGFloat(pixels.pixelsWide) / code.bounds.width)
    var runs = 0, previous = false
    for y in 0..<pixels.pixelsHigh {
      var ink = false
      for x in 0..<width {
        if let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
          color.alphaComponent > 0.2 && color.brightnessComponent < 0.84 {
          ink = true
          break
        }
      }
      if ink && !previous { runs += 1 }
      previous = ink
    }
    print("Line number ink bands", runs, "in", width, "pixels")
    guard runs >= code.codeLineStarts.count else { throw Issue("missing line number glyphs") }
    print("PASS rendered line number glyphs")

    func activeFeed(_ view: NSView) -> FeedScroll? {
      guard !view.isHidden else { return nil }
      if let f = view as? FeedScroll { return f }
      for child in view.subviews { if let f = activeFeed(child) { return f } }
      return nil
    }
    guard let feed = activeFeed(host), feed.chat === chat else { throw Issue("missing timeline") }
    var history = [
      Line(id: "first/q", kind: .user, text: "长对话里，怎样确认新回复没有打断阅读？"),
      Line(id: "first/a", kind: .agent, text: """
        ## 阅读位置检查
        先向上翻几屏，记住正在读的那一行。即使有新的回复，**这一行也应该停在原处**。

        | 操作 | 预期表现 |
        | --- | --- |
        | 继续阅读 | 正文保持原位 |
        | 收到回复 | 底部提示有新内容 |
        | 回到最新消息 | 显示完整回复 |
        """),
      Line(id: "second/q", kind: .user, text: "不用鼠标也能回到最新消息吗？"),
      Line(id: "second/a", kind: .agent, text: "可以。按 **⌥⌘↓** 回到最新消息，再次向上滚动就能继续阅读历史。")
    ]
    for i in 1...30 {
      history.append(Line(id: "p\(i)/q", kind: .user, text: "再检查一次滚动位置。"))
      history.append(Line(id: "p\(i)/a", kind: .agent, text: "第 \(i) 次检查完成。"))
    }
    history.append(Line(id: "more/live", kind: .agent, text: "正在汇总本轮结果。"))
    chat.activeTurn = "more"
    chat.running = true
    chat.lines = history
    try await wait("long history") { feed.stamp == chat.revision && feed.maximum > 1500 }
    feed.contentView.scroll(to: .zero)
    feed.reflectScrolledClipView(feed.contentView)
    try await wait("reading old messages") { feed.reading != nil && feed.y < 1 }
    let before = feed.incrementalUpdates
    let delta = "已核对滚动位置和新增回复。"
    chat.event("item/agentMessage/delta", ["threadId": chat.sessionID, "turnId": "more",
      "itemId": "live", "delta": delta], nil)
    chat.flushText()
    try await wait("deferred reply") { feed.deferredThrough == chat.revision }
    try await capture("reading")
    guard feed.deferredThrough == chat.revision, feed.reading != nil, feed.y < 1,
      chat.lines.last?.text.hasSuffix(delta) == true else { throw Issue("lost deferred reply or anchor") }
    guard feed.returnToLatest() else { throw Issue("missing return control") }
    try await wait("return to latest") {
      feed.reading == nil && feed.deferredThrough == nil && feed.stamp == chat.revision
    }
    guard feed.incrementalUpdates == before + 1 else { throw Issue("expected one catch-up") }
    print("PASS deferred reply preserved the reading position and caught up once")

    chat.running = false
    chat.activeTurn = ""
    chat.lines = progress
    try await wait("restored conversation") { feed.stamp == chat.revision }
    // Exercise the actual search shortcut and field editor, including the
    // production matching, highlight and result-count views.
    let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
      context: nil, characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40)!
    guard window.performKeyEquivalent(with: key) else { throw Issue("search shortcut unavailable") }
    try await wait("search field") { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
    guard let field = window.firstResponder as? NSTextView else { throw Issue("missing search field") }
    field.insertText("整理", replacementRange: NSRange(location: 0, length: field.string.utf16.count))
    try await wait("search query") { store.query == "整理" }
    let matches = store.rows.filter { $0.title.localizedCaseInsensitiveContains(store.query) }
    guard matches.map(\.id) == ["fixture-0", "fixture-5"] else { throw Issue("unexpected search results") }
    func searchKey(_ text: String, _ code: UInt16) {
      let flags: NSEvent.ModifierFlags = [125, 126].contains(code) ? [.function, .numericPad] : []
      window.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!)
    }
    try await capture("search")
    model.commands.send(.search)
    try await wait("repeated search selects the current query") {
      window.firstResponder === field && field.selectedRange() == NSRange(location: 0, length: 2)
    }
    field.setMarkedText("tongbu", selectedRange: NSRange(location: 6, length: 0),
      replacementRange: field.selectedRange())
    try await Task.sleep(for: .milliseconds(100))
    guard field.hasMarkedText(), store.query == "整理", model.chat === chat
    else { throw Issue("session search used uncommitted IME text") }
    field.insertText("同步", replacementRange: field.markedRange())
    try await wait("session search commits the candidate") { !field.hasMarkedText() && store.query == "同步" }
    searchKey("\u{F701}", 125)
    searchKey("\u{1b}", 53)
    try await wait("Esc returns to the same composer") {
      store.query.isEmpty && model.chat === chat && (window.firstResponder as? MessageView)?.chat === chat
    }
    print("PASS native search, repeated shortcut, IME candidate and Esc without switching conversations")
    do {
      chat.lines = history
      try await wait("long history for local find") { feed.stamp == chat.revision && feed.maximum > 1500 }
      delegate.installMenu()
      guard let menu = NSApp.mainMenu?.items.compactMap({ $0.submenu }).first(where: { $0.title == "会话" }),
        let composer = window.firstResponder as? MessageView, composer.chat === chat
      else { throw Issue("missing menu or composer before Find") }
      func invoke(_ key: String, _ flags: NSEvent.ModifierFlags = .command) throws {
        guard let item = menu.items.first(where: {
          $0.keyEquivalent == key && $0.keyEquivalentModifierMask == flags
        }), delegate.validateMenuItem(item), let action = item.action,
          NSApp.sendAction(action, to: item.target, from: item)
        else { throw Issue("missing or disabled conversation command " + key) }
      }
      let draft = chat.draft
      for (key, tab) in [("1", InspectorTab.activity), ("2", .files), ("3", .diff)] {
        try invoke(key, [.command, .option])
        guard let item = menu.items.first(where: { $0.keyEquivalent == key }),
          delegate.validateMenuItem(item), item.state == .on,
          chat.inspector == tab, chat.draft == draft, model.chat === chat
        else { throw Issue("panel shortcut changed the conversation or lost menu state") }
      }
      try invoke("3", [.command, .option])
      guard chat.inspector == nil else { throw Issue("repeating the panel shortcut did not close it") }
      print("PASS activity, file and diff menu shortcuts, checkmarks and repeated toggle")
      composer.setMarkedText("保留我的草稿", selectedRange: NSRange(location: 6, length: 0),
        replacementRange: NSRange(location: draft.utf16.count, length: 0))
      try invoke("f")
      try await wait("Find field") { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
      guard let editor = window.firstResponder as? NSTextView, !composer.hasMarkedText(),
        chat.draft == draft + "保留我的草稿" else { throw Issue("Find lost the active composition") }
      editor.insertText("第 2", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
      searchKey("\r", 36)
      try await wait("Return after paste finds first result") { feed.visibleIDs.contains("a/p2/a/0") }
      try invoke("g")
      try await wait("Find Next") { feed.visibleIDs.contains("a/p20/a/0") }
      try await capture("find")
      try invoke("g", [.command, .shift])
      try await wait("Find Previous") { feed.visibleIDs.contains("a/p2/a/0") }
      try invoke("f")
      try await wait("Find selects the current query") {
        window.firstResponder === editor && editor.selectedRange() == NSRange(location: 0, length: 3)
      }
      editor.setMarkedText("输入", selectedRange: NSRange(location: 2, length: 0),
        replacementRange: editor.selectedRange())
      let position = feed.y
      try invoke("g")
      try await Task.sleep(for: .milliseconds(200))
      guard editor.hasMarkedText(), abs(feed.y - position) < 2,
        let panel = menu.items.first(where: { $0.keyEquivalent == "1" }),
        !delegate.validateMenuItem(panel) else { throw Issue("Find or a panel command interrupted IME") }
      editor.unmarkText()
      searchKey("\u{1b}", 53)
      try await wait("Esc returns from Find") { window.firstResponder === composer }
      guard chat.draft == draft + "保留我的草稿", model.chat === chat, store.query.isEmpty, !chat.running
      else { throw Issue("Find changed the conversation, sent a message or lost a draft") }
      let selectedCode = Line(id: "selected/code", kind: .agent, text: "```swift\nlet 值 = 1\nprint(值)\n```")
      chat.lines = [selectedCode]
      try await wait("selectable code") {
        feed.stamp == chat.revision && numbered(host)?.string.contains("print(值)") == true
      }
      guard let document = numbered(host), window.makeFirstResponder(document) else {
        throw Issue("Missing selectable code for Find")
      }
      document.setSelectedRange((document.string as NSString).range(of: "值", options: .backwards))
      try invoke("f")
      try await wait("Find starts with selected code") {
        guard let field = window.firstResponder as? NSTextView else { return false }
        return field.isFieldEditor && field.string == "值" && field.selectedRange() == NSRange(location: 0, length: 1)
      }
      try invoke("l")
      try await wait("Focus command closes Find") { window.firstResponder === composer }
      // With Find closed, Next from the last occurrence and Previous
      // from the first code occurrence should both reach the earlier row.
      let gap = (0..<40).map { Line(id: "gap/\($0)", kind: .agent, text: "正文 \($0)") }
      chat.lines = [Line(id: "prior/q", kind: .user, text: "这个值是什么？")] + gap + [selectedCode]
      try await wait("long selection fixture") { feed.stamp == chat.revision && feed.maximum > 600 }
      for previous in [false, true] {
        guard feed.returnToLatest() else { throw Issue("Cannot show selected code") }
        try await wait("visible code before Find command") {
          !feed.visibleIDs.contains("m/prior/q") && numbered(host)?.string.contains("print(值)") == true
        }
        guard let source = numbered(host), window.makeFirstResponder(source) else {
          throw Issue("Cannot focus code before Find command")
        }
        source.setSelectedRange((source.string as NSString).range(of: "值", options: previous ? [] : .backwards))
        try invoke("g", previous ? [.command, .shift] : .command)
        try await wait("Find command steps from selected code") {
          (window.firstResponder as? NSTextView)?.isFieldEditor == true && feed.visibleIDs.contains("m/prior/q")
        }
        try invoke("l")
        try await wait("Focus command after stepping") { window.firstResponder === composer }
      }
      precondition(feed.returnToLatest())
      chat.draft = draft
      print("PASS local Find menu, immediate Return, next, previous, IME, draft and focus")
    }
    chat.lines = [
      Line(id: "q/math", kind: .user, text: "用公式说明一元二次方程的解，再给一个例子。"),
      Line(id: "a/math", kind: .agent, text: #"""
        ## 一元二次方程
        对于 $ax^2 + bx + c = 0$，当 $a \ne 0$ 时，求根公式为

        $$
        x = \frac{-b \pm \sqrt{b^2 - 4ac}}{2a}
        $$

        令 $\Delta = b^2 - 4ac$，实数根的个数取决于判别式的符号。

        | 判别式 | 实数根 |
        | --- | --- |
        | $\Delta > 0$ | 两个不同的根 |
        | $\Delta = 0$ | 两个相等的根 |

        例如 $x^2 - 5x + 6 = 0$ 的两个根为 $x_1 = 2$ 和 $x_2 = 3$。
        """#)
    ]
    try await capture("math")
    window.appearance = NSAppearance(named: .darkAqua)
    try await capture("math-dark")
    window.appearance = NSAppearance(named: .aqua)
    NSApplication.shared.applicationIconImage = NSImage(contentsOfFile: "Assets/Tandem.icns")
    let updates = TandemUpdater(), sampler = SessionSampler()
    let sample = SessionSampler()
    sample.start(window) {}
    guard sample.active, window.recorder === sample else { throw Issue("missing transcript sampler") }
    sample.stop()
    guard !sample.active, window.recorder == nil, sample.report.contains("采样无效"),
      sample.report.contains("CPU") else { throw Issue("short sample must be rejected") }
    print("PASS in-app sampler finds the transcript and rejects incomplete sessions")
    let other = Chat(.codex, rows[5], rows[5].cwd)
    other.ready = true
    other.opened = true
    other.draft = "保留第二个会话的草稿"
    model.register(other)
    guard window.performKeyEquivalent(with: key) else { throw Issue("cannot reopen search") }
    try await wait("search field again") { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
    guard let editor = window.firstResponder as? NSTextView else { throw Issue("missing search editor") }
    editor.insertText("没有匹配的标题", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
    try await wait("second search") { store.query == "没有匹配的标题" }
    try await Task.sleep(for: .milliseconds(90))
    // Down follows the new query without waiting for a SwiftUI frame.
    editor.insertText("整理", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
    searchKey("\u{F701}", 125)
    guard window.firstResponder === editor, model.chat === chat, editor.string == "整理"
    else { throw Issue("arrow key left search or switched immediately") }
    searchKey("\r", 36)
    try await wait("Return opens the second match") {
      model.chat === other && store.query.isEmpty && (window.firstResponder as? MessageView)?.chat === other
    }
    guard other.draft == "保留第二个会话的草稿" else { throw Issue("search changed the draft") }
    print("PASS immediate paste, Down and Return open the selected conversation with its own draft")
    delegate.installMenu()
    guard let menu = NSApp.mainMenu?.items.compactMap({ $0.submenu }).first(where: { $0.title == "会话" }),
      let back = menu.items.first(where: { $0.keyEquivalent == "[" && $0.keyEquivalentModifierMask == .command }),
      let forward = menu.items.first(where: { $0.keyEquivalent == "]" && $0.keyEquivalentModifierMask == .command }),
      let composer = window.firstResponder as? MessageView,
      delegate.validateMenuItem(back), !delegate.validateMenuItem(forward)
    else { throw Issue("missing navigation shortcuts or invalid initial menu state") }
    func navigate(_ item: NSMenuItem, to target: Chat) throws {
      guard delegate.validateMenuItem(item), let action = item.action,
        NSApp.sendAction(action, to: item.target, from: item), model.chat === target
      else { throw Issue("navigation failed for " + item.title) }
    }
    let original = other.draft
    composer.setMarkedText("输入", selectedRange: NSRange(location: 2, length: 0),
      replacementRange: NSRange(location: original.utf16.count, length: 0))
    chat.running = true
    other.running = true
    try navigate(back, to: chat)
    guard !composer.hasMarkedText(), other.draft == original + "输入",
      !delegate.validateMenuItem(back) else { throw Issue("Back lost an active composition or shifted history") }
    try await wait("Back restores composer") { (window.firstResponder as? MessageView)?.chat === chat }
    guard window.performKeyEquivalent(with: key) else { throw Issue("search after Back") }
    try await wait("search restores and selects the last keyword") {
      guard let field = window.firstResponder as? NSTextView, field.isFieldEditor else { return false }
      return field.string == "整理" && field.selectedRange() == NSRange(location: 0, length: 2)
    }
    guard let resumedSearch = window.firstResponder as? NSTextView else { throw Issue("missing search editor") }
    resumedSearch.insertText("整理", replacementRange: resumedSearch.selectedRange())
    try navigate(forward, to: other)
    try await wait("Forward dismisses search") {
      store.query.isEmpty && (window.firstResponder as? MessageView)?.chat === other
    }
    // Deliberately do not yield between any of these changes.
    let first = Chat(.codex, nil, root.appendingPathComponent("first").path)
    let last = Chat(.codex, nil, root.appendingPathComponent("last").path)
    for tab in [first, last] {
      tab.ready = true
      tab.opened = true
      model.register(tab)
      model.focus(tab)
    }
    try navigate(back, to: first)
    try navigate(back, to: other)
    try navigate(forward, to: first)
    model.commands.send(.inspector(.files))
    try navigate(forward, to: last)
    model.commands.send(.inspector(.diff))
    guard first.inspector == .files, last.inspector == .diff, other.inspector == nil
    else { throw Issue("a cached conversation received another tab's panel command") }
    model.dismiss(first)
    try navigate(back, to: other)
    model.dismiss(last)
    guard !delegate.validateMenuItem(forward), other.draft == original + "输入"
    else { throw Issue("closed tab survived in history or draft changed") }
    chat.running = false
    print("PASS native navigation, IME, search dismissal, immediate switching and tab closure")
    try await wait("second timeline") {
      activeFeed(host)?.chat === other && activeFeed(host)?.stamp == other.revision &&
        (window.firstResponder as? MessageView)?.chat === other
    }
    guard delegate.validateMenuItem(back), window.performKeyEquivalent(with: key)
    else { throw Issue("missing history or search before account change") }
    try await wait("search before account change") { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
    guard let accountSearch = window.firstResponder as? NSTextView else { throw Issue("missing search editor") }
    accountSearch.insertText("整理", replacementRange: accountSearch.selectedRange())
    try await wait("account search query") { store.query == "整理" }
    (window.firstResponder as? NSTextView)?.setMarkedText("shuru",
      selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: 2, length: 0))
    guard let project = menu.items.first(where: { $0.keyEquivalent == "t" }),
      let nextTab = menu.items.first(where: { $0.keyEquivalent == "}" && $0.keyEquivalentModifierMask == [.command, .shift] }),
      !delegate.validateMenuItem(project), !delegate.validateMenuItem(nextTab)
    else { throw Issue("project shortcut interrupted a search candidate") }
    // A ready page with no messages can still be connected to the old
    // login. WindowTest opens this same directory after the switch.
    let oldBlank = Chat(.codex, nil, root.path)
    oldBlank.opened = true
    oldBlank.ready = true
    model.register(oldBlank)
    store.accountDidChange.send()
    guard !delegate.validateMenuItem(back), !delegate.validateMenuItem(forward), store.query.isEmpty,
      model.chat === other, other.draft == original + "输入", model.tabs.contains(where: { $0 === chat })
    else { throw Issue("account change retained navigation or touched a draft") }
    try await wait("account search closed") { (window.firstResponder as? NSTextView)?.isFieldEditor != true }
    model.commands.send(.focusComposer)
    try await wait("composer after account change") { (window.firstResponder as? MessageView)?.chat === other }
    guard !delegate.validateMenuItem(nextTab) else { throw Issue("tab shortcut crossed accounts") }
    guard store.query.isEmpty else { throw Issue("old field editor revived search after an account change") }
    print("PASS account change clears search and history while preserving open drafts")
    defaults.set(-1, forKey: "Tandem.recents.visibility")
    try await wait("hidden sidebar keeps numbered shortcuts") {
      visibleRow(host, other.id) == nil && model.numberedSidebar != nil
    }
    guard let second = activeFeed(host) else { throw Issue("missing second timeline") }
    try await WindowTest.run(delegate, chat: other, feed: second, root: root)
    guard oldBlank.sessionID.isEmpty, oldBlank.lines.isEmpty, !oldBlank.hasDraft, model.chat !== oldBlank
    else { throw Issue("new project action reused a previous account's connection") }
    defaults.set(1, forKey: "Tandem.recents.visibility")
    try await wait("visible sidebar updates numbered shortcuts") { model.numberedSidebar?.item(1) != nil }
    try await checkSidebarScroll()
    let settingsWindow = Delegate.makePreferencesWindow()
    settingsWindow.alphaValue = 0
    settingsWindow.ignoresMouseEvents = true
    settingsWindow.orderFront(nil)
    for (name, page) in [("settings", PreferencesPane.Page.general), ("appearance", .appearance), ("performance", .display),
                         ("preferences-reading", .reading), ("updates", .updates)] {
      let content = NSHostingView(rootView: PreferencesPane(page: page,
        updates: updates, sampler: sampler, model: model, startSample: {}))
      settingsWindow.contentView = content
      try await Task.sleep(for: .milliseconds(240))
      content.layoutSubtreeIfNeeded()
      let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds)!
      content.cacheDisplay(in: content.bounds, to: bitmap)
      try bitmap.representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent(name + ".png"))
    }
    settingsWindow.orderOut(nil)
    print("PASS native settings and math previews")
    window.styleMask.remove(.fullSizeContentView)
    window.appearance = nil
    NSApp.activate()
    window.makeKeyAndOrderFront(nil)
    try await wait("workspace focus before photo preview") { window.isKeyWindow }
    try await checkPhotos(window, root: root)
  }

  @MainActor static func checkProjectOrder(_ projects: [SidebarProject], defaults: UserDefaults) throws {
    let first = projects[0].id, second = projects[1].id
    let missing = SidebarProject.key("/offline")
    var layout = ProjectArrangement()
    guard first != second, SidebarProject.key("/é") != SidebarProject.key("/e\u{301}"),
      layout.move(second, to: first, in: [first, second]),
      layout.arrange(projects).map(\.id) == [second, first],
      !layout.move(missing, to: first, in: [first, second]) else { throw Issue("project move") }
    layout.order.insert(missing, at: 1)
    guard layout.move(second, to: first, in: [second, first]), layout.order == [first, missing, second]
    else { throw Issue("Reordering lost a project on an unloaded page") }
    layout.toggle(second)
    layout.save("A", defaults: defaults)
    guard ProjectArrangement.load("A", defaults: defaults) == layout,
      ProjectArrangement.load("B", defaults: defaults) == ProjectArrangement(),
      let data = defaults.data(forKey: "A"), data.range(of: Data(projects[0].path.utf8)) == nil
    else { throw Issue("Project preferences crossed workspaces or stored a plain path") }
    layout.order = []
    layout.toggle(second)
    layout.save("A", defaults: defaults)
    guard defaults.data(forKey: "A") == nil else { throw Issue("Reset failed") }
    print("PASS project order, hidden pages, distinct names, per-account folds and reset")
  }

  @MainActor static func press(_ window: NSWindow, at point: NSPoint) {
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      window.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
    }
  }

  // Use a private preference domain. Press the switch in the actual settings
  // window, including when SwiftUI renders it without an NSSwitch subview.
  @MainActor static func checkGlass(_ settings: PreferencesPane, in window: NSWindow, defaults: UserDefaults,
    verify: (Bool, SidebarStyle) async throws -> Void) async throws {
    let host = NSHostingView(rootView: settings.defaultAppStorage(defaults))
    window.contentView = host
    try await Task.sleep(for: .milliseconds(350))
    host.layoutSubtreeIfNeeded()
    let point = NSPoint(x: host.bounds.width - 46, y: host.bounds.height - 146)
    for expected in [false, true] {
      press(window, at: point)
      try await Task.sleep(for: .milliseconds(300))
      guard defaults.object(forKey: GlassMode.key) as? Bool == expected else { throw Issue("Glass preference lost") }
      for style in [SidebarStyle.floating, .attached] {
        let inset: CGFloat = style == .floating ? 66 : 126
        press(window, at: NSPoint(x: host.bounds.width - inset, y: host.bounds.height - 232))
        try await Task.sleep(for: .milliseconds(300))
        guard defaults.string(forKey: SidebarStyle.key) == style.rawValue,
          defaults.bool(forKey: GlassMode.key) == expected else { throw Issue("Sidebar and material preferences") }
        try await verify(expected, style)
      }
    }
    print("PASS native glass and sidebar settings with marked text")
  }

  @MainActor static func checkPhotoUndo(_ editor: MessageView, chat: Chat, sender: ComposerSender,
    window: NSWindow, board: NSPasteboard, repeated: [Attachment]) async throws {
    guard let undo = editor.undoManager, window.makeFirstResponder(editor)
    else { throw Issue("Missing attachment undo manager") }
    func settle() async throws {
      editor.breakUndoCoalescing()
      for _ in 0..<100 {
        try await Task.sleep(for: .milliseconds(12))
        if undo.groupingLevel == 0 { return }
      }
      throw Issue("Attachment undo group did not close")
    }
    let original = chat.photos
    let ids = original.map(\.id)
    editor.insertText("先写", replacementRange: NSRange(location: 0, length: 0))
    try await settle()
    editor.setSelectedRange(NSRange(location: 0, length: 2))
    MessageTools.insertInDraft(Line(kind: .user, text: "问题", photos: repeated),
      quoted: true, chat: chat, window: window)
    try await settle()
    let combined = chat.photos.map(\.id)
    let quoted = "先写\n\n> 问题\n\n"
    guard chat.draft == quoted, combined.count == ids.count + repeated.count,
      Set(combined).count == combined.count, undo.canUndo else { throw Issue("Missing quoted photos") }
    undo.undo()
    guard editor.string == "先写", chat.draft == "先写", chat.photos.map(\.id) == ids,
      undo.canRedo else { throw Issue("Quote did not undo as one edit") }
    undo.redo()
    guard chat.draft == quoted, chat.photos.map(\.id) == combined
    else { throw Issue("Redo changed the order of identical images") }
    undo.undo()
    guard undo.canUndo else { throw Issue("Quote erased earlier typing history") }
    undo.undo()
    guard chat.draft.isEmpty, editor.string.isEmpty else { throw Issue("Earlier typing did not undo") }
    sender.removePhoto(ids[1], in: chat)
    try await settle()
    guard chat.photos.map(\.id) == [ids[0], ids[2]] else { throw Issue("Wrong image removed") }
    undo.undo()
    guard chat.photos.map(\.id) == ids else { throw Issue("Undo changed photo order") }
    guard MessageClipboard.copy(repeated, to: board), editor.attach(board)
    else { throw Issue("Fixture image paste failed") }
    var sent = false
    editor.send = { sent = true }
    sender.submit(chat)
    editor.send = nil
    guard !sent, chat.importingImages, chat.photos.map(\.id) == ids
    else { throw Issue("Return submitted only part of a pending photo batch") }
    for _ in 0..<500 where chat.importingImages { try await Task.sleep(for: .milliseconds(10)) }
    guard !chat.importingImages else { throw Issue("Fixture image paste did not finish") }
    try await settle()
    let pasted = chat.photos.map(\.id)
    undo.undo()
    guard chat.photos.map(\.id) == ids else { throw Issue("Paste did not undo in one step") }
    undo.redo()
    guard chat.photos.map(\.id) == pasted, pasted.count == ids.count + repeated.count
    else { throw Issue("Paste redo lost image identities") }
    editor.send = { chat.photos = [] }
    sender.submit(chat)
    editor.send = nil
    guard chat.photos.isEmpty, !undo.canUndo, !undo.canRedo
    else { throw Issue("Photo-only send left a stale undo operation") }
    chat.photos = original
    sender.bind(editor, firstPhoto: ids.first)
    guard editor.attach(board) else { throw Issue("Second image paste failed") }
    editor.setMarkedText("shuoming", selectedRange: NSRange(location: 8, length: 0),
      replacementRange: NSRange(location: 0, length: 0))
    let marked = editor.markedRange()
    for _ in 0..<500 where chat.importingImages { try await Task.sleep(for: .milliseconds(10)) }
    guard !chat.importingImages, editor.hasMarkedText(), editor.markedRange() == marked,
      editor.string == "shuoming", chat.photos.count == ids.count + repeated.count
    else { throw Issue("An asynchronous image paste interrupted composition") }
    editor.finishComposition()
    chat.draft = ""
    editor.syncDraft("")
    chat.photos = original
    print("PASS pending photo import blocks submission and preserves marked text")
    print("PASS grouped photo paste, caption and typing undo, removal, redo and submission boundary")
  }

  @MainActor static func checkPhotos(_ window: NSWindow, root: URL) async throws {
    func png(_ color: NSColor) -> Data {
      let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 120, pixelsHigh: 80,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
      color.setFill()
      NSRect(x: 0, y: 0, width: 120, height: 80).fill()
      NSGraphicsContext.restoreGraphicsState()
      return bitmap.representation(using: .png, properties: [:])!
    }
    let blue = png(.blue)
    let photos = [Attachment(data: png(.green)), Attachment(data: png(.red)), Attachment(data: blue)]
    let repeated = [Attachment(data: blue)] + photos
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let text = "保留原文 e\u{301}\r\n"
    let captioned = Line(kind: .user, text: text, photos: photos)
    guard MessageClipboard.copy(captioned, to: board),
      let written = board.string(forType: .string), written.utf8.elementsEqual(text.utf8)
    else { throw Issue("copy changed caption bytes") }
    let baseline = board.changeCount
    let invalid = Attachment(data: Data([0, 1, 2]))
    guard !MessageClipboard.copy("", to: board),
      !MessageClipboard.copy(Line(kind: .user, text: ""), to: board),
      !MessageClipboard.copy([photos[0], invalid], to: board),
      board.changeCount == baseline, board.string(forType: .string) == text
    else { throw Issue("invalid copy replaced the existing clipboard") }
    guard MessageClipboard.copy(Line(kind: .user, text: "", photos: repeated), to: board),
      board.pasteboardItems?.count == repeated.count,
      MessageClipboard.copy([photos[1]], to: board), board.pasteboardItems?.count == 1,
      let image = (board.readObjects(forClasses: [NSImage.self], options: [:]) as? [NSImage])?.first,
      image.isValid else { throw Issue("copy failed to preserve the requested attachments") }
    print("PASS isolated clipboard, exact caption, empty and broken images, batch and single image")
    var selection = PhotoSelection(repeated, selecting: photos[2].id)!
    selection.next()
    guard selection.current.id == photos[2].id, PhotoSelection(photos, selecting: UUID()) == nil
    else { throw Issue("photo selection used content instead of identity") }
    for _ in 0...repeated.count { selection.previous() }
    guard selection.current.id == repeated[0].id else { throw Issue("moved before the first photo") }

    let container = NSView()
    window.contentView = container
    window.setContentSize(NSSize(width: 840, height: 550))
    let chat = Chat(.codex, nil, root.path)
    defer { chat.close() }
    chat.photos = photos
    let sender = ComposerSender()
    let scroll = NSScrollView(frame: NSRect(x: 40, y: 130, width: 300, height: 60))
    let editor = MessageView(frame: scroll.contentView.bounds)
    editor.chat = chat
    editor.isRichText = false
    editor.allowsUndo = true
    scroll.documentView = editor
    container.addSubview(scroll)
    sender.bind(editor, firstPhoto: photos.first?.id)
    try await checkPhotoUndo(editor, chat: chat, sender: sender, window: window, board: board, repeated: repeated)
    let strip = NSHostingView(rootView: PhotoStrip(items: photos,
      remove: { id in chat.photos.removeAll { $0.id == id } },
      onDismiss: { sender.resumeTyping(in: chat) }))
    strip.frame = NSRect(x: 40, y: 40, width: 262, height: 64)
    container.addSubview(strip)
    try await Task.sleep(for: .milliseconds(300))
    func click(_ x: CGFloat, _ y: CGFloat) {
      let point = strip.convert(NSPoint(x: x, y: strip.isFlipped ? y : strip.bounds.height - y), to: nil)
      for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        NSApp.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
      }
    }
    guard window.makeFirstResponder(editor) else { throw Issue("missing draft before preview") }
    editor.setMarkedText("说明", selectedRange: NSRange(location: 2, length: 0),
      replacementRange: NSRange(location: 0, length: 0))
    click(131, 32)
    for _ in 0..<100 where window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(20)) }
    guard let sheet = window.attachedSheet, let panel = sheet.contentView else { throw Issue("no draft preview") }
    func expect(red: Bool) async throws -> NSBitmapImageRep {
      for _ in 0..<40 {
        try await Task.sleep(for: .milliseconds(50))
        panel.layoutSubtreeIfNeeded()
        guard let bitmap = panel.bitmapImageRepForCachingDisplay(in: panel.bounds) else { continue }
        panel.cacheDisplay(in: panel.bounds, to: bitmap)
        guard let pixel = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?
          .usingColorSpace(.deviceRGB) else { continue }
        if (red ? pixel.redComponent - pixel.blueComponent : pixel.blueComponent - pixel.redComponent) > 0.5 {
          return bitmap
        }
      }
      throw Issue("preview did not display the selected photo")
    }
    func key(_ text: String, _ code: UInt16) {
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
        modifierFlags: code == 53 ? [] : [.function, .numericPad], timestamp: ProcessInfo.processInfo.systemUptime,
        windowNumber: sheet.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
        isARepeat: false, keyCode: code)!
      if !sheet.performKeyEquivalent(with: event) { sheet.sendEvent(event) }
    }
    try await Task.sleep(for: .milliseconds(450))
    let preview = try await expect(red: true)
    try preview.representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent("photos.png"))
    let priorAppearance = NSApp.appearance
    defer { NSApp.appearance = priorAppearance }
    for (choice, expected) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
      TandemAppearance.apply(choice)
      for _ in 0..<40 where sheet.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != expected {
        try await Task.sleep(for: .milliseconds(25))
      }
      guard window.attachedSheet === sheet,
        sheet.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == expected
      else { throw Issue("open image preview did not follow " + choice) }
      _ = try await expect(red: true)
    }
    print("PASS open photo sheet follows dark and light appearance without losing selection")
    key("\u{F703}", 124)
    _ = try await expect(red: false)
    key("\u{F702}", 123)
    _ = try await expect(red: true)
    key("\u{1b}", 53)
    for _ in 0..<100 where window.attachedSheet != nil || window.firstResponder !== editor {
      try await Task.sleep(for: .milliseconds(20))
    }
    guard window.attachedSheet == nil, window.firstResponder === editor,
      !editor.hasMarkedText(), chat.draft == "说明", chat.photos.map(\.id) == photos.map(\.id)
    else { throw Issue("preview changed attachments, lost composition or did not restore focus") }
    click(160, 12)
    try await Task.sleep(for: .milliseconds(150))
    guard chat.photos.map(\.id) == [photos[0].id, photos[2].id], window.attachedSheet == nil
    else { throw Issue("thumbnail removal target") }
    print("PASS draft preview, previous and next, Escape, IME, composer focus and exact removal")
  }
}
