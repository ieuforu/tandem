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
      for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        w.sendEvent(
          NSEvent.mouseEvent(
            with: t, location: NSPoint(x: 484, y: host.bounds.height - (engine == .agy ? 118 : 87)),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        )
      }
      try await Task.sleep(for: .milliseconds(900))
      print(engine, "restore", restored.failure ?? String(restored.archived.count))
      guard restored.archived.isEmpty,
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
    for i in 0..<53 {
      let sid = UUID().uuidString.lowercased()
      let raw = String(decoding: data, as: UTF8.self).replacingOccurrences(of: id, with: sid)
        .replacingOccurrences(of: "original", with: "sample-\(i)")
      try Data(raw.utf8).write(
        to: bulk.appendingPathComponent("rollout-2026-12-25T10-00-00-" + sid + ".jsonl"))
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
  }
}
