import Combine
import SwiftUI

@main struct SessionTests {
  @MainActor static func main() async throws {
    _ = NSApplication.shared
    let dir = URL(fileURLWithPath: CommandLine.arguments[1])
    let home = dir.appendingPathComponent("home." + UUID().uuidString)
    let folder = home.appendingPathComponent("sessions/2026/12/25")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    precondition(setenv("CODEX_HOME", home.path, 1) == 0)
    precondition(ProcessInfo.processInfo.environment["CODEX_HOME"] == home.path)
    let domain = UUID().uuidString
    let defaults = UserDefaults(suiteName: domain)!
    defer { defaults.removePersistentDomain(forName: domain) }
    let model = Model()
    model.storage = home.appendingPathComponent("test.plist")
    let id = "019b5e88-5123-751b-8de8-123456789012"
    let timestamp = "2026-12-25T10:00:00.000Z"
    let fixture: [(String, JSON)] = [
      (
        "session_meta",
        [
          "id": id, "timestamp": timestamp, "cwd": "/tmp", "originator": "codex_cli_rs",
          "cli_version": "0.130.0", "source": "cli", "model_provider": "openai",
        ]
      ),
      (
        "response_item",
        [
          "type": "message", "role": "user",
          "content": [["type": "input_text", "text": "original"]],
        ]
      ),
      (
        "event_msg",
        [
          "type": "user_message", "message": "original", "images": [], "local_images": [],
          "text_elements": [],
        ]
      ),
    ]
    var data = Data()
    for (type, payload) in fixture {
      data.append(
        try JSONSerialization.data(withJSONObject: [
          "timestamp": timestamp, "type": type, "payload": payload,
        ]))
      data.append(10)
    }
    try data.write(
      to: folder.appendingPathComponent("rollout-2026-12-25T10-00-00-" + id + ".jsonl"))
    let row = Session(id: id, title: "original", cwd: "/tmp")
    if CommandLine.arguments.contains("--first-draft") {
      try await testFirstDraft(model, row: row)
      return
    }
    if CommandLine.arguments.contains("--account") {
      try await testAccountChange(row, model: model)
      return
    }
    if CommandLine.arguments.contains("--writer") {
      try await testWriter(row, model: model, defaults: defaults)
      return
    }
    for engine in [Engine.agy, .codex] {
      let s = Sessions(defaults: defaults)
      model.selected = engine
      model.snapshots[engine] = Snapshot(info: "", canList: true, sessions: [row])
      let tab = Chat(engine, row, row.cwd)
      model.register(tab)
      let rename = Sessions.Selection(engine: engine, operation: .rename, row: row)
      await s.apply(rename, row: row, name: "  研究笔记  ", model: model)
      print(engine, "rename", s.failure ?? tab.title)
      guard tab.title == "研究笔记" else { exit(1) }
      let archive = Sessions.Selection(engine: engine, operation: .archive, row: row)
      tab.draft = "draft"
      await s.apply(archive, row: row, model: model)
      precondition(s.failure != nil && model.tabs.count == 1)
      tab.draft = ""
      tab.running = true
      await s.apply(archive, row: row, model: model)
      precondition(s.failure != nil && model.tabs.count == 1)
      tab.running = false
      if engine == .codex {
        let index = RecentStore()
        index.start(model, network: false)
        s.recent = index
        var removed = [String]()
        let moves = index.archiveChanged.sink { change in
          if change.archived { removed.append(change.id) }
        }
        defer { moves.cancel() }
        model.focus(tab)
        for _ in 0..<100 where !tab.ready { try await Task.sleep(for: .milliseconds(30)) }
        precondition(tab.ready)
        // A completed chat still owns its thread. A read-only preview alone
        // would never exercise the cross-process writer conflict.
        _ = try await tab.rpc.call("thread/resume", ["threadId": id, "excludeTurns": true])
        tab.attached = true
        let invalid = Session(id: "invalid", title: "bad", cwd: "/tmp")
        index.rows.append(RecentEntry(invalid))
        index.toggle(invalid.id)
        await s.apply(.init(engine: engine, operation: .archive, row: invalid), row: invalid, model: model)
        precondition(s.failure != nil && model.chat === tab && index.archivingID == nil)
        precondition(removed.isEmpty && index.pins.contains(invalid.id) && index.rows.last?.id == invalid.id)
        print("PASS rejected archive rollback")
        index.toggle(id)
        s.present(.archive, engine, row)
        let confirm = NSHostingView(rootView: SessionSheet(item: archive, sessions: s, model: model))
        let dialog = NSWindow(contentRect: NSRect(origin: .zero, size: confirm.fittingSize),
          styleMask: .borderless, backing: .buffered, defer: false)
        dialog.contentView = confirm
        dialog.alphaValue = 0
        dialog.orderFront(nil)
        try await Task.sleep(for: .milliseconds(200))
        confirm.layoutSubtreeIfNeeded()
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
          dialog.sendEvent(NSEvent.mouseEvent(with: type, location: NSPoint(x: 343, y: 35),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: dialog.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
        }
        for _ in 0..<100 where index.archivingID == nil { try await Task.sleep(for: .milliseconds(1)) }
        precondition(index.archivingID == id && model.chat === tab && s.selection == nil)
        for _ in 0..<200 where s.working { try await Task.sleep(for: .milliseconds(30)) }
        dialog.orderOut(nil)
        guard let blank = model.chat, blank !== tab, blank.sessionID.isEmpty,
          blank.cwd == NSHomeDirectory(), blank.lines.isEmpty, model.tabs.count == 1,
          !index.pins.contains(id), !index.rows.contains(where: { $0.id == id }),
          index.archivingID == nil, removed == [id] else { print(s.failure ?? "archive failed"); exit(21) }
        print("PASS archive transition")
        model.dismiss(blank)
        index.stop()
      } else {
        await s.apply(archive, row: row, model: model)
      }
      print(engine, "archive", s.failure ?? "ok")
      guard model.tabs.isEmpty else { exit(2) }
      let restored = Sessions(defaults: defaults)
      await restored.load(engine)
      print(
        engine, "library", restored.failure ?? String(describing: restored.archived.map(\.title)))
      guard let saved = restored.archived.first, saved.title == "研究笔记", saved.id == id else {
        exit(3)
      }
      precondition(restored.matchingArchive(" 研究笔记\n").map(\.id) == [id])
      precondition(restored.matchingArchive(" /TMP ").map(\.id) == [id])
      precondition(restored.matchingArchive("未命中").isEmpty)
      let library = Sessions.Selection(engine: engine, operation: .library)
      let host = NSHostingView(
        rootView: SessionSheet(item: library, sessions: restored, model: model).background(
          Color.white))
      let w = NSWindow(
        contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: .borderless,
        backing: .buffered, defer: false)
      w.contentView = host
      w.alphaValue = 0
      w.orderFront(nil)
      try await Task.sleep(for: .milliseconds(800))
      host.layoutSubtreeIfNeeded()
      let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
      host.cacheDisplay(in: host.bounds, to: rep)
      try rep.representation(using: .png, properties: [:])!.write(
        to: dir.appendingPathComponent(engine.command + ".png"))
      try await pressRestore(in: host, id: saved.id)
      for _ in 0..<160 where restored.working || !restored.archived.isEmpty {
        try await Task.sleep(for: .milliseconds(50))
      }
      print(engine, "restore", restored.failure ?? String(restored.archived.count))
      guard restored.failure == nil, !restored.working, restored.archived.isEmpty,
        model.snapshots[engine]?.sessions?.first?.title == saved.title
      else { exit(4) }
      await restored.load(engine)
      precondition(restored.archived.isEmpty && restored.failure == nil)
      if engine == .agy {
        precondition(
          Sessions(defaults: defaults).visible([row], engine).first?.title == saved.title)
      } else {
        let rpc = RPC()
        try await rpc.connect(.codex, cwd: "/tmp")
        let result = try await rpc.call("thread/list", ["currentAccountOnly": true, "limit": 50])
        rpc.close()
        let rows = try Bridge.parse(.codex, reply: result)
        print("refresh", rows.map(\.title))
        guard rows.first?.title == saved.title else { exit(5) }
      }
      w.orderOut(nil)
    }
    // Use a second, stock codex app-server against the same isolated home.
    // No auth files, real threads, model requests or user clipboard involved.
    let recent = RecentStore()
    recent.start(model, network: true)
    defer { recent.stop() }
    func waitFor(_ name: String, _ test: () -> Bool) async throws {
      for _ in 0..<200 {
        if test() {
          print("PASS", name)
          return
        }
        try await Task.sleep(for: .milliseconds(50))
      }
      print("FAIL", name, recent.rows.count, recent.failure ?? "")
      exit(9)
    }
    try await waitFor("initial thread/list") {
      recent.rows.contains { $0.id == id } && !recent.loading
    }
    let manager = Sessions(defaults: defaults)
    manager.recent = recent
    let old = Chat(.codex, row, row.cwd)
    model.register(old)
    model.chat = old
    let pending = Task {
      await manager.apply(.init(engine: .codex, operation: .archive, row: row), row: row, model: model)
    }
    for _ in 0..<100 where recent.archivingID == nil { try await Task.sleep(for: .milliseconds(1)) }
    precondition(recent.archivingID == id && model.chat === old)
    model.newHomeChat()
    let switched = model.chat
    switched?.draft = "切换后保留"
    await pending.value
    precondition(manager.failure == nil && model.chat === switched && model.tabs.count == 1)
    precondition(switched?.draft == "切换后保留")
    switched?.draft = ""
    model.dismiss(switched!)
    print("PASS navigation during archive")
    await manager.apply(.init(engine: .codex, operation: .library), row: row, model: model)
    precondition(manager.failure == nil)
    let peer = RPC()
    try await peer.connect(.codex, cwd: "/tmp")
    let changed = Date()
    _ = try await peer.call("thread/name/set", ["threadId": id, "name": "来自另一进程"])
    try await waitFor("cross-process rename") {
      recent.rows.contains { $0.id == id && $0.title == "来自另一进程" }
    }
    print("rename delay", Date().timeIntervalSince(changed))
    _ = try await peer.call("thread/archive", ["threadId": id])
    recent.check(active: true)
    try await waitFor("cross-process archive") { !recent.rows.contains { $0.id == id } }
    _ = try await peer.call("thread/unarchive", ["threadId": id])
    recent.restart()
    try await waitFor("reattach restores archived row") {
      recent.rows.contains { $0.id == id } && !recent.loading
    }
    peer.close()
    let first = RecentStore.identity([
      "userId": "fake-user", "workspaceRouting": ["chatgptAccountId": "A"],
    ])
    let second = RecentStore.identity([
      "userId": "fake-user", "workspaceRouting": ["chatgptAccountId": "B"],
    ])
    precondition(!first.isEmpty && first != second && RecentStore.identity([:]).isEmpty)
    print("PASS account and workspace separation")
    let ranking = RecentStore()
    var a = RecentEntry(
      Session(id: "A", title: "A", cwd: "/tmp", updated: Date(timeIntervalSince1970: 10)),
      status: "active")
    let b = RecentEntry(
      Session(id: "B", title: "B", cwd: "/tmp", updated: Date(timeIntervalSince1970: 20)))
    ranking.merge([b, a], more: false)
    a.updated = Date(timeIntervalSince1970: 30)
    let input = "waitingOnUserInput", approval = "waitingOnApproval"
    for (flags, expected) in [([input], input), ([input, approval], approval), ([approval, input], approval),
      ([approval], approval), ([input], input), (["unknown"], "active"), ([], "active")] {
      let status: JSON = ["type": "active", "activeFlags": flags]
      let data: JSON = ["id": a.id, "name": a.title, "cwd": a.cwd, "updatedAt": 30, "status": status]
      let page = try RecentStore.parse(["data": [data]])
      precondition(page.count == 1 && page[0].isActive && page[0].status == expected)
      ranking.merge(page + [b], more: false)
      precondition(ranking.rows.map(\.id) == ["B", "A"] && ranking.rows.last?.status == expected)
    }
    a.status = "idle"
    ranking.merge([a, b], more: false)
    precondition(ranking.rows.map(\.id) == ["A", "B"] && !ranking.rows[0].isActive)
    print("PASS stable ordering during streaming, user input and approval, re-ranked on completion")
    recent.stop()
    let many = dir.appendingPathComponent("many")
    let bulk = many.appendingPathComponent("sessions/2026/12/25")
    try FileManager.default.createDirectory(at: bulk, withIntermediateDirectories: true)
    let archive = many.appendingPathComponent("archived_sessions")
    try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
    var archiveIDs = Set<String>()
    for i in 0..<53 {
      let sid = UUID().uuidString.lowercased()
      let raw = String(decoding: data, as: UTF8.self).replacingOccurrences(of: id, with: sid)
        .replacingOccurrences(of: "original", with: "sample-\(i)")
      try Data(raw.utf8).write(
        to: bulk.appendingPathComponent("rollout-2026-12-25T10-00-00-" + sid + ".jsonl"))
      let aid = UUID().uuidString.lowercased()
      archiveIDs.insert(aid)
      let saved = raw.replacingOccurrences(of: sid, with: aid)
        .replacingOccurrences(of: "sample-\(i)", with: String(format: "归档 Note-%02d", i))
      try Data(saved.utf8).write(
        to: archive.appendingPathComponent("rollout-2026-12-25T10-00-00-" + aid + ".jsonl"))
    }
    precondition(setenv("CODEX_HOME", many.path, 1) == 0)
    let list = RecentStore()
    list.start(model, network: true)
    defer { list.stop() }
    try await waitFor("50 rows, server cursor") {
      list.rows.count == 50 && !list.loading && !list.cursor.isEmpty
    }
    list.refresh(more: true)
    try await waitFor("53 unique rows") { Set(list.rows.map(\.id)).count == 53 && !list.loading }
    list.refresh()
    try await waitFor("older page retained after refresh") {
      list.rows.count == 53 && !list.loading && list.cursor.isEmpty
    }
    try await testArchivePages(archiveIDs, defaults: defaults, model: model, index: list)
  }

  @MainActor static func testFirstDraft(_ model: Model, row: Session) async throws {
    let tab = Chat(.codex, nil, row.cwd)
    model.register(tab)
    model.chat = tab
    tab.opened = true
    await tab.open()
    let initial = tab.rpc
    let attachment = Attachment(data: Data([1, 2, 3]))
    tab.draft = "  第一条还没发  "
    tab.photos = [attachment]
    guard tab.ready, tab.canSend else { throw Issue(tab.error) }
    model.meter.invalidateAccount()
    model.previousLoginTabs.insert(tab.id)
    tab.retryReading()
    tab.reconcile(force: true)
    tab.submit()
    await tab.open()
    precondition(!initial.connected && tab.requiresAccountConfirmation && !tab.canSend)
    precondition(tab.isLocalFirstDraft && tab.photos.first?.id == attachment.id)
    await tab.continueFirstDraft()
    let fresh = tab.rpc
    guard fresh !== initial, fresh.connected, tab.ready, tab.canSend else { throw Issue(tab.error) }
    precondition(!model.previousLoginTabs.contains(tab.id) && !tab.requiresAccountConfirmation)
    precondition(tab.draft == "  第一条还没发  " && tab.photos.first?.id == attachment.id)
    precondition(!tab.attached && tab.lines.isEmpty && tab.sessionID.isEmpty && !tab.running)
    await tab.continueFirstDraft()
    precondition(tab.rpc === fresh)
    let list = try await fresh.call("thread/list", ["limit": 50])
    precondition(list.rows("data").allSatisfy { $0.str("id") == row.id })
    print("PASS explicit first-draft reconnect, text and photo preserved, no automatic send")
    tab.draft = ""
    tab.photos = []
    model.dismiss(tab)

    let known = Chat(.codex, row, row.cwd)
    model.register(known)
    known.draft = "已有会话"
    model.meter.invalidateAccount()
    await known.continueFirstDraft()
    precondition(known.requiresAccountConfirmation && !known.canSend && !known.rpc.connected)
    precondition(known.draft == "已有会话" && known.sessionID == row.id)
    known.draft = ""
    model.dismiss(known)
    print("PASS existing thread cannot use local draft action")
  }

  @MainActor static func testAccountChange(_ row: Session, model: Model) async throws {
    let manager = Sessions()
    let peer = RPC()
    defer { peer.close() }
    try await peer.connect(.codex, cwd: row.cwd)
    _ = try await peer.call("thread/list", ["limit": 50])
    let params: JSON = ["threadId": row.id, "excludeTurns": true]
    for mode in ["idle", "running", "loss", "queued", "previous", "timer"] {
      let tab = Chat(.codex, row, row.cwd)
      model.register(tab)
      await tab.open()
      guard tab.ready else { throw Issue(tab.error) }
      let writer = tab.rpc
      _ = try await writer.call("thread/resume", params)
      tab.attached = true
      tab.draft = "保留草稿"
      let original = tab.lines.map(\.text)
      precondition(original.contains("original"))
      if mode == "timer" {
        tab.running = true
        // Long sleeps may be coalesced by macOS. Measure the actual transition,
        // not the order in which two nearby timers wake the test process.
        let start = ContinuousClock.now
        var released: Duration?
        let observer = tab.$ready.sink { ready in
          if !ready && released == nil { released = start.duration(to: .now) }
        }
        defer { observer.cancel() }
        tab.finish()
        while (tab.rpc === writer || !tab.ready) && start.duration(to: .now) < .seconds(75) {
          try await Task.sleep(for: .milliseconds(200))
        }
        let elapsed = start.duration(to: .now)
        print("Default timer", String(describing: released), "ready after", elapsed, tab.link, tab.error)
        guard let released, released >= .seconds(60), released < .seconds(75),
          tab.ready, !tab.attached, tab.rpc !== writer, !writer.process.isRunning else {
          throw Issue("Default idle writer did not retire on time")
        }
        print("PASS default idle release", released)
      } else {
        if mode == "running" || mode == "loss" {
          tab.running = true
          tab.activeTurn = "fixture-turn"
        }
        if mode == "queued" { tab.submit() }
        if mode == "previous" { model.previousLoginTabs.insert(tab.id) }
        else { model.meter.invalidateAccount() }
        if mode == "running" || mode == "loss" {
          precondition(tab.running && tab.rpc === writer && writer.connected)
          guard !tab.canSupplement else { throw Issue("Old tab can steer after login change") }
          tab.supplement()
          if mode == "loss" { writer.lost() } else { tab.finish() }
        }
        for _ in 0..<100 where tab.running { try await Task.sleep(for: .milliseconds(10)) }
        guard !tab.running, !writer.connected, !tab.ready, !tab.canSend else {
          throw Issue("Old tab still owns writer or can send: " + mode)
        }
        let saved = tab.draft
        tab.draft = ""
        await manager.apply(.init(engine: .codex, operation: .archive, row: row), row: row, model: model)
        precondition(manager.failure?.contains("账号") == true && !tab.ended && !tab.archiving)
        tab.draft = saved
        if mode == "previous" { model.previousLoginTabs.remove(tab.id) }
        tab.submit()
        tab.retryReading()
        tab.reconcile(force: true)
        await tab.open()
        try await Task.sleep(for: .milliseconds(mode == "loss" ? 1400 : 80))
        precondition(!tab.ready && !tab.canSend && !tab.rpc.connected && !tab.changingConnection)
        print("PASS switched account", mode)
      }
      precondition(tab.lines.map(\.text) == original && tab.draft == "保留草稿")
      try await RPC.waitForExit(of: row.id)
      _ = try await peer.call("thread/resume", params)
      _ = try await peer.call("thread/archive", ["threadId": row.id])
      _ = try await peer.call("thread/unarchive", ["threadId": row.id])
      tab.draft = ""
      model.dismiss(tab)
    }
  }

  @MainActor static func testLoss(_ row: Session, model: Model, defaults: UserDefaults) async throws {
    let manager = Sessions(defaults: defaults)
    let archive = Sessions.Selection(engine: .codex, operation: .archive, row: row)
    for mode in ["loss", "loss", "loss", "close", "timeout", "reconnect"] {
      let tab = Chat(.codex, row, row.cwd)
      model.register(tab)
      await tab.open()
      let writer = tab.rpc
      _ = try await writer.call("thread/resume", ["threadId": row.id, "excludeTurns": true])
      tab.attached = true
      guard writer.process.suspend() else { throw Issue("Cannot pause fixture CLI") }
      let resume = Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(mode == "timeout" ? 2300 : 800))
        _ = writer.process.resume()
      }
      let oldLoss = writer.onLoss
      if mode == "close" { writer.close() } else { writer.lost() }
      writer.lost()
      if mode == "reconnect" {
        tab.draft = "重连期间保留"
        tab.retryReading()
        for _ in 0..<300 where !tab.ready { try await Task.sleep(for: .milliseconds(20)) }
        await resume.value
        let current = tab.rpc
        oldLoss?("stale")
        precondition(tab.ready && current !== writer && !writer.process.isRunning && current.connected)
        precondition(tab.draft == "重连期间保留" && tab.link == .normal)
        tab.draft = ""
        model.dismiss(tab)
        print("PASS reconnect after loss and captured stale callback")
        continue
      }
      model.dismiss(tab)
      await manager.apply(archive, row: row, model: model)
      let exited = !writer.process.isRunning
      await resume.value
      if mode == "timeout" {
        guard manager.failure?.contains("退出") == true else { throw Issue("Expected exit timeout") }
        try await RPC.waitForExit(of: row.id)
        await manager.apply(archive, row: row, model: model)
      } else if !exited || manager.failure != nil {
        throw Issue("Archive raced \(mode): \(manager.failure ?? "child still running")")
      }
      if let error = manager.failure { throw Issue(error) }
      await manager.apply(.init(engine: .codex, operation: .library), row: row, model: model)
      if let error = manager.failure { throw Issue(error) }
      precondition(tab.ended && !writer.connected && model.tabs.isEmpty)
      print("PASS dismiss and immediate archive", mode)
    }
  }

  @MainActor static func testBackgroundRetirement(_ row: Session, model: Model,
    defaults: UserDefaults) async throws {
    let recent = RecentStore()
    recent.start(model, network: false)
    defer { recent.stop() }
    let manager = Sessions(defaults: defaults)
    manager.recent = recent
    let archive = Sessions.Selection(engine: .codex, operation: .archive, row: row)
    let live = Chat(.codex, nil, row.cwd)
    model.register(live)
    await live.open()
    live.opened = true
    live.running = true
    let other = live.rpc
    defer { live.running = false; model.dismiss(live) }
    var archived = 0
    let changes = recent.archiveChanged.sink { if $0.archived { archived += 1 } }
    defer { changes.cancel() }
    for n in 1...6 {
      let tab = Chat(.codex, row, row.cwd)
      model.register(tab)
      model.chat = tab
      await tab.open()
      tab.opened = true
      let writer = tab.rpc
      _ = try await writer.call("thread/resume", ["threadId": row.id, "excludeTurns": true])
      tab.attached = true
      guard writer.process.suspend() else { throw Issue("Cannot delay fixture writer") }
      let resume = Task { @MainActor in
        try? await Task.sleep(for: .milliseconds(800))
        _ = writer.process.resume()
      }
      var pages = [Chat]()
      for _ in 0..<3 {
        let page = Chat(.codex, nil, row.cwd)
        model.register(page)
        pages.append(page)
        recent.choose(RecentEntry(Session(id: page.id.uuidString, title: "page", cwd: row.cwd)), tab: page)
      }
      for _ in 0..<100 where writer.connected { try await Task.sleep(for: .milliseconds(5)) }
      guard !writer.connected, writer.process.isRunning else {
        await resume.value
        throw Issue("Expected an evicted tab with the child still exiting")
      }
      let pending = Task { await manager.apply(archive, row: row, model: model) }
      try await Task.sleep(for: .milliseconds(50))
      let waiting = tab.archiving && writer.process.isRunning && !tab.ended
      if waiting { await manager.apply(archive, row: row, model: model) }
      if n == 4 { pending.cancel() }
      if n == 5 { tab.draft = "等待时新增" }
      if n == 6 { model.previousLoginTabs.insert(tab.id) }
      await pending.value
      await resume.value
      if n >= 4 {
        precondition(waiting && manager.failure != nil && !tab.ended && !tab.archiving)
        precondition(archived == 3 && recent.archivingID == nil)
        if n == 5 { precondition(tab.draft == "等待时新增"); tab.draft = "" }
        if n == 6 { model.previousLoginTabs.remove(tab.id) }
        try await RPC.waitForExit(of: row.id)
        let read = try await other.call("thread/list", ["limit": 50, "archived": false])
        precondition(read.rows("data").contains { $0.str("id") == row.id })
        model.dismiss(tab)
        for page in pages { model.dismiss(page) }
        print("PASS eviction wait aborted, thread still unarchived", ["cancel", "draft", "account"][n - 4])
        continue
      }
      if let error = manager.failure { throw Issue(error) }
      precondition(archived == n)
      precondition(waiting && tab.ended && !writer.process.isRunning && !tab.archiving)
      precondition(live.running && live.rpc === other && other.connected && model.chat === pages.last)
      await manager.apply(.init(engine: .codex, operation: .library), row: row, model: model)
      if let error = manager.failure { throw Issue(error) }
      for page in pages { model.dismiss(page) }
      print("PASS background eviction, delayed exit, immediate archive and unrelated active RPC", n)
    }
  }

  @MainActor static func testWriter(_ row: Session, model: Model, defaults: UserDefaults) async throws {
    let manager = Sessions(defaults: defaults)
    let archive = Sessions.Selection(engine: .codex, operation: .archive, row: row)
    let restore = Sessions.Selection(engine: .codex, operation: .library)
    let peer = RPC()
    defer { peer.close() }
    try await peer.connect(.codex, cwd: row.cwd)
    _ = try await peer.call("thread/list", ["limit": 50])
    let params: JSON = ["threadId": row.id, "excludeTurns": true]
    try await testLoss(row, model: model, defaults: defaults)
    try await testBackgroundRetirement(row, model: model, defaults: defaults)
    for n in 1...20 {
      let tab = Chat(.codex, row, row.cwd)
      model.register(tab)
      await tab.open()
      guard tab.ready else { throw Issue(tab.error) }
      let original = tab.lines.map(\.text)
      precondition(original.contains("original"))
      _ = try await tab.rpc.call("thread/resume", params)
      tab.attached = true
      if n == 2 || n == 3 {
        // Only suspend this fixture's CLI. Keep the refresh pending across
        // the deadline without relying on the speed of the local machine.
        let writer = tab.rpc
        guard writer.process.suspend() else { throw Issue("Cannot pause test CLI") }
        do {
          defer { _ = writer.process.resume() }
          tab.reconcile(force: true)
          tab.scheduleWriterRelease(after: .milliseconds(10))
          try await Task.sleep(for: .milliseconds(100))
          precondition(tab.link == .refreshing && tab.rpc === writer && writer.connected)
          if n == 3 { tab.running = true }
        }
        if n == 3 {
          for _ in 0..<250 where tab.link == .refreshing {
            try await Task.sleep(for: .milliseconds(20))
          }
          try await Task.sleep(for: .milliseconds(50))
          precondition(tab.link == .normal && tab.rpc === writer && writer.connected && tab.ready)
          print("PASS new turn retained writer across refresh deadline")
          tab.finish()
          tab.scheduleWriterRelease(after: .milliseconds(10))
        }
        for _ in 0..<250 where tab.rpc === writer || !tab.ready {
          try await Task.sleep(for: .milliseconds(20))
        }
        guard tab.rpc !== writer, tab.ready, !tab.attached, !writer.connected, !writer.process.isRunning else {
          throw Issue("Refresh swallowed idle release: \(tab.link), connected=\(writer.connected)")
        }
        precondition(tab.lines.map(\.text) == original)
        _ = try await peer.call("thread/resume", params)
        _ = try await peer.call("thread/archive", ["threadId": row.id])
        _ = try await peer.call("thread/unarchive", ["threadId": row.id])
        _ = try await tab.rpc.call("thread/resume", params)
        tab.attached = true
        print("PASS idle deadline during refresh, peer acquired writer")
      }
      if n == 1 {
        do {
          _ = try await peer.call("thread/archive", ["threadId": row.id])
          throw Issue("Second CLI unexpectedly archived a live writer")
        } catch {
          guard error.localizedDescription.contains("already has an active writer") else { throw error }
        }
        print("PASS reproduced second CLI conflict")
        tab.draft = "保留草稿"
        tab.archiving = true
        precondition(!tab.canSend)
        tab.archiving = false
        tab.running = true
        tab.scheduleWriterRelease(after: .milliseconds(10))
        try await Task.sleep(for: .milliseconds(60))
        precondition(tab.attached && tab.rpc.connected)
        tab.finish()
        let writer = tab.rpc
        tab.scheduleWriterRelease(after: .milliseconds(10))
        for _ in 0..<250 where tab.rpc === writer || !tab.ready {
          try await Task.sleep(for: .milliseconds(20))
        }
        precondition(tab.ready && !tab.attached && !writer.connected)
        precondition(tab.draft == "保留草稿" && tab.lines.map(\.text) == original)
        tab.draft = ""
        _ = try await peer.call("thread/resume", params)
        await manager.apply(archive, row: row, model: model)
        precondition(manager.failure?.contains("另一个连接") == true && !tab.ended && !tab.archiving)
        print("PASS idle release, external writer, draft and history preserved")
        _ = try await peer.call("thread/archive", ["threadId": row.id])
        _ = try await peer.call("thread/unarchive", ["threadId": row.id])
        _ = try await tab.rpc.call("thread/resume", params)
        tab.attached = true
      }
      await manager.apply(archive, row: row, model: model)
      if let error = manager.failure { throw Issue(error) }
      precondition(tab.ended && !tab.rpc.connected && model.tabs.isEmpty)
      await manager.apply(restore, row: row, model: model)
      if let error = manager.failure { throw Issue(error) }
      print("PASS writer archive/restore", n)
    }
  }

  // Row coordinates depend on the search field, font and engine-specific
  // notice. This sheet has a single archived row, also on older macOS.
  @MainActor static func pressRestore(in host: NSView, id: String) async throws {
    let target = "archive.restore." + id
    for _ in 0..<80 {
      host.layoutSubtreeIfNeeded()
      var pending: [Any] = [host]
      var seen = Set<ObjectIdentifier>()
      while let node = pending.popLast() {
        guard let element = node as? any NSAccessibilityProtocol,
          seen.insert(ObjectIdentifier(element)).inserted else { continue }
        if element.accessibilityRole() == .button {
          let identifier = element.accessibilityIdentifier() ?? ""
          let named = element.accessibilityTitle() == "恢复" || element.accessibilityLabel() == "恢复"
          if (identifier == target || (identifier.isEmpty && named)), element.accessibilityPerformPress() { return }
        }
        pending += element.accessibilityChildren() ?? []
        if let view = node as? NSView { pending += view.subviews }
      }
      try await Task.sleep(for: .milliseconds(50))
    }
    // An offscreen SwiftUI List can render without publishing AX children.
    // In the single-row fixture the list and footer have fixed heights.
    // Dispatch to this test window only. The caller verifies the restored ID.
    guard let window = host.window else { throw Issue("Missing archive test window") }
    let point = NSPoint(x: host.bounds.width - 65, y: 352)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
      else { throw Issue("Cannot click restore") }
      window.sendEvent(event)
    }
  }

  @MainActor static func testArchivePages(_ ids: Set<String>, defaults: UserDefaults,
    model: Model, index: RecentStore) async throws {
    var first = JSON(), next = "", calls = [String]()
    var failFirst = true, repeatOnce = true, cycleOnce = true
    let sessions = Sessions(defaults: defaults, listArchives: { rpc, params in
      precondition(params["currentAccountOnly"] as? Bool == true && params["archived"] as? Bool == true)
      let cursor = params.str("cursor")
      calls.append(cursor)
      if failFirst { failFirst = false; throw Issue("Archive offline") }
      if cursor == "tail" {
        // A late server page still includes the row we just restored.
        defer { cycleOnce = false }
        return ["data": [first], "nextCursor": cycleOnce ? next : ""]
      }
      var reply = try await rpc.call("thread/list", params)
      let rows = reply.rows("data")
      if cursor.isEmpty {
        precondition(rows.count == 50)
        first = rows[0]
        next = reply.str("nextCursor")
      } else {
        precondition(cursor == next && rows.count == 3 && reply.str("nextCursor").isEmpty)
        reply["data"] = rows + [rows[0], first]
        reply["nextCursor"] = repeatOnce ? cursor : "tail"
        repeatOnce = false
      }
      return reply
    })
    sessions.present(.library, .codex)
    guard let sheet = sessions.selection else { throw Issue("Missing archive sheet") }
    await sessions.load(.codex)
    precondition(sessions.loadFailed && sessions.failure != nil && sessions.archived.isEmpty && sessions.cursor.isEmpty)
    await sessions.load(.codex)
    let initial = sessions.archived.map(\.id)
    guard !sessions.loadFailed, sessions.failure == nil, initial.count == 50, !next.isEmpty,
      sessions.cursor == next, let older = ids.subtracting(initial).first, let row = sessions.archived.first
    else { throw Issue("Archive retry lost the first page") }
    precondition(sessions.matchingArchive(" \t ").map(\.id) == initial)
    precondition(sessions.matchingArchive(" 归档 nOTE- ").map(\.id) == initial)
    precondition(sessions.matchingArchive(older).isEmpty && sessions.cursor == next)
    await sessions.load(.codex)
    precondition(sessions.loadFailed && sessions.cursor == next && sessions.archived.map(\.id) == initial)
    await sessions.load(.codex)
    let all = sessions.archived.map(\.id)
    precondition(!sessions.loadFailed && sessions.failure == nil && sessions.cursor == "tail")
    precondition(all.count == 53 && all.starts(with: initial) && Set(all) == ids)
    precondition(sessions.matchingArchive(older.uppercased()).map(\.id) == [older])
    precondition(sessions.matchingArchive(row.title).map(\.id) == [row.id])
    await sessions.apply(sheet, row: row, model: model)
    precondition(sessions.failure == nil && sessions.matchingArchive(row.id).isEmpty)
    await sessions.load(.codex)
    precondition(sessions.loadFailed && sessions.cursor == "tail" && sessions.archived.count == 52)
    await sessions.load(.codex)
    precondition(!sessions.loadFailed && sessions.failure == nil && sessions.cursor.isEmpty)
    precondition(sessions.archived.map(\.id) == Array(all.dropFirst()))
    precondition(calls == ["", "", next, next, "tail", "tail"])
    print("PASS archived list reload, filter, duplicate pages, cursor cycles and restored row exclusion")

    // Invalidate the account after the real second reply but before load
    // can publish its rows. Keep sidebar refreshes suspended during the race.
    model.setWorkspaceSuspended(true)
    let stale = Sessions(defaults: defaults, listArchives: { rpc, params in
      let reply = try await rpc.call("thread/list", params)
      if !params.str("cursor").isEmpty {
        index.restart()
        index.accountDidChange.send()
      }
      return reply
    })
    stale.recent = index
    stale.present(.library, .codex)
    guard let generation = stale.selection?.generation else { throw Issue("Missing archive generation") }
    await stale.load(.codex)
    precondition(stale.archived.count == 50 && !stale.cursor.isEmpty)
    await stale.load(.codex)
    precondition(index.searchGeneration != generation && stale.selection == nil && !stale.loadFailed)
    precondition(stale.failure?.contains("账号") == true && stale.archived.isEmpty && stale.cursor.isEmpty)
    print("PASS account change discards in-flight archive results and retry state")
  }
}
