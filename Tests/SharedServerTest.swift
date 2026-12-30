import Foundation

@main @MainActor struct SharedServerTest {
  static let cwd = ProcessInfo.processInfo.environment["CODEX_HOME"]!
  static func gate(_ name: String, _ data: Data = Data()) throws {
    try data.write(to: URL(fileURLWithPath: cwd + "/" + name))
  }
  static func until(_ chat: Chat, _ label: String, _ test: () -> Bool) async throws {
    for _ in 0..<600 {
      if test() { return }
      try await Task.sleep(for: .milliseconds(20))
    }
    throw Issue("\(label): \(chat.error), running=\(chat.running), last=\(chat.lines.last?.text ?? "-")")
  }
  static func main() async {
    do { try await exercise() }
    catch { print("FAIL", error); exit(1) }
  }
  static func exercise() async throws {
    precondition(SharedCodexHost.socketPath == cwd + "/app-server-control/app-server-control.sock")
    let observer = RPC()
    try await observer.connect(.codex, cwd: cwd)
    defer { observer.close() }
    guard observer.shared, !observer.process.isRunning else { throw Issue("Spawned a private writer") }
    let status = try await observer.call("remoteControl/status/read", [:])
    precondition(status.str("status") == "disabled")
    print("PASS official Unix socket handshake without changing Remote or spawning a writer")
    // Force the 64-bit frame length for a request on this connection.
    let large = String(repeating: "测试", count: 12_000)
    let empty = try await observer.call("thread/list", ["limit": 1, "cwd": "/" + large])
    precondition((empty["data"] as? [JSON])?.isEmpty == true)
    print("PASS large UTF-8 request on shared transport")
    let a = Chat(.codex, nil, cwd)
    defer { a.close() }
    await a.open()
    guard a.ready, a.rpc.shared else { throw Issue("open A: " + a.error) }
    a.draft = "First turn"
    a.submit()
    try await until(a, "first delta") { a.lines.last?.text == "第一段" }
    let session = Session(id: a.sessionID, title: "handoff", cwd: cwd, updated: nil)
    let loaded = try await observer.call("thread/loaded/list", [:])
    precondition((loaded["data"] as? [String])?.contains(a.sessionID) == true)
    observer.close()
    let b = Chat(.codex, session, cwd + "/stale")
    defer { b.close() }
    b.draft = "保留草稿"
    await b.open()
    guard b.running, b.ready, b.activeTurn == a.activeTurn, !b.activeTurn.isEmpty else {
      throw Issue("join B: \(b.error), status=\(b.lastStatus)")
    }
    precondition(b.cwd == cwd && b.draft == "保留草稿")
    print("PASS shared resume corrects a restored folder without discarding the draft")
    try await until(b, "resume prefix") { b.lines.last?.text == "第一段" }
    try gate("middle")
    for peer in [a,b] {
      try await until(peer, "live delta") { peer.lines.last?.text == "第一段 / 第二段" }
    }
    print("PASS same thread, turn, snapshot and live text")
    a.close()
    let turn = b.activeTurn
    let queued = "\t接力期间排队 e\u{301}\r\n"
    b.draft = queued
    b.enqueueDraft(after: turn)
    guard let entry = b.queuedMessages.first, !b.queuePaused else { throw Issue("Could not queue during handoff") }
    b.draft = "保留草稿"
    precondition(b.completionTimes[turn] == nil)
    b.rpc.lost()
    precondition(!b.ready)
    try await until(b, "reconnect") { b.ready && b.running && b.activeTurn == turn }
    try await until(b, "recovered text") { b.lines.last?.text == "第一段 / 第二段" }
    print("PASS automatic reconnect to the same active turn after both clients disconnect")
    // Drop only one client's terminal notification, keeping the actual
    // subscription open. A wake must discover the result without a resend.
    let sleeping = Chat(.codex, session, cwd)
    defer { sleeping.close() }
    sleeping.draft = "未发送"
    await sleeping.open()
    precondition(sleeping.activeTurn == turn && sleeping.running)
    let oldRPC = sleeping.rpc
    let receive = oldRPC.onEvent
    var missed = false
    oldRPC.onEvent = { method, params, request in
      if method == "turn/completed" { missed = true; return }
      receive?(method, params, request)
    }
    try gate("finish")
    try await until(b, "disconnect A") { !b.running }
    try await until(sleeping, "missed completion") { missed }
    precondition(sleeping.running && sleeping.activeTurn == turn)
    oldRPC.onEvent = receive
    sleeping.recoverSharedConnection()
    try await until(sleeping, "read-only wake recovery") { !sleeping.running }
    precondition(sleeping.rpc === oldRPC && sleeping.ready && sleeping.lastStatus == "completed"
      && sleeping.draft == "未发送" && sleeping.lines.last?.text == "第一段 / 第二段 / 第三段")
    print("PASS wake recovers a missed final event on the original shared subscription")
    sleeping.close()
    precondition(b.lines.filter { $0.kind == .agent }.map(\.text) == ["第一段 / 第二段 / 第三段"])
    precondition(b.draft == "保留草稿")
    precondition(b.queuePaused && !b.canConfirmQueued)
    precondition(b.workspaceDraft.text.utf8.elementsEqual((queued + "\n保留草稿").utf8))
    precondition(b.withdrawQueued(entry.id)?.utf8.elementsEqual(queued.utf8) == true)
    print("PASS B continues after A closes, reconnect keeps the draft and paused queue")
    let c = Chat(.codex, session, cwd)
    defer { c.close() }
    await c.open()
    guard c.ready, !c.running else { throw Issue("idle join C: " + c.error) }
    guard let liveTime = b.completionTimes[turn], let restoredTime = c.completionTimes[turn],
      abs(restoredTime.timeIntervalSince(liveTime)) < 2 else {
      throw Issue("Missing or inconsistent shared completion time")
    }
    print("PASS live and restored reply completion times agree")
    let next = cwd + "/app-server-control"
    _ = try await c.rpc.call("thread/settings/update", ["threadId": session.id, "cwd": next])
    try await until(b, "shared directory") { b.cwd == next && c.cwd == next }
    b.event("thread/settings/updated", ["threadId": "other", "threadSettings": ["cwd": cwd]], nil)
    b.event("thread/settings/updated", ["threadId": session.id, "threadSettings": ["cwd": "../bad"]], nil)
    precondition(b.cwd == next && b.draft == "保留草稿")
    _ = try await c.rpc.call("thread/settings/update", ["threadId": session.id, "cwd": cwd])
    try await until(b, "restore directory") { b.cwd == cwd && c.cwd == cwd }
    print("PASS directory follows shared settings and ignores foreign or invalid paths")
    c.draft = "Second turn"
    c.submit()
    try await until(b, "remote start") { b.running && b.lines.last?.text == "interrupt me" }
    precondition(b.activeTurn == c.activeTurn)
    b.stop()
    for peer in [b,c] {
      try await until(peer, "remote interrupt") { !peer.running && peer.lastStatus == "interrupted" }
    }
    try gate("stopped")
    print("PASS external turn start and cross-client interruption")
    b.close()
    let tool = try await c.rpc.call("turn/start", [
      "threadId": session.id, "approvalPolicy": "untrusted",
      "input": [["type": "text", "text": "Ask for approval"]]])
    let tid = tool.obj("turn").str("id")
    try await until(c, "original approval") { c.requests.count == 1 }
    let d = Chat(.codex, session, cwd)
    defer { d.close() }
    await d.open()
    try await until(d, "pending approval after attach") { d.requests.count == 1 && d.activeTurn == tid }
    guard d.requests[0].detail.contains("print(314159)") else { throw Issue("Unexpected command") }
    d.respond(d.requests[0], allow: false)
    for peer in [c,d] {
      try await until(peer, "approval resolution") { !peer.running && peer.requests.isEmpty }
    }
    print("PASS joining client can decline an outstanding approval")
    try await imageSteers()
    #if canImport(AppKit)
      let model = Model()
      let domain = "Tandem.Tests." + UUID().uuidString
      let defaults = UserDefaults(suiteName: domain)!
      defer { defaults.removePersistentDomain(forName: domain) }
      func above(_ n: Int?, _ max: Int? = 1000) -> Bool {
        CompactionPolicy.reached(used: n, capacity: max, defaults: defaults)
      }
      precondition(!above(749) && above(750) && above(1001))
      precondition(!above(nil) && !above(900, nil) && !above(900, 0))
      defaults.set(90, forKey: CompactionPolicy.key)
      precondition(!above(899) && above(900))
      defaults.set(0, forKey: CompactionPolicy.key)
      precondition(!above(1000))
      defaults.removeObject(forKey: CompactionPolicy.key)
      print("PASS 75% default, exact threshold, override, unknown capacity and native mode")
      let compaction = ContextCompaction(model, defaults: defaults)
      defer { withExtendedLifetime(compaction) {} }
      model.tabs = [c, d]
      c.draft = "long task"
      c.submit()
      try await until(c, "local task") { !c.running && c.lines.last?.text == "long reply" }
      precondition(above(c.contextUsed, c.contextMax))
      let previous = c.lastTurnID
      try await until(c, "compact") { !c.running && c.lastTurnID != previous }
      precondition(c.lastStatus == "completed" && c.sessionID == session.id && !c.automaticCompaction)
      precondition(c.lines.last?.label == "contextCompaction" && !above(c.contextUsed, c.contextMax))
      try await until(d, "remote maintenance") { !d.running && d.lastTurnID == c.lastTurnID }
      print("PASS one compaction on the shared thread after a high-usage local turn")
      for mode in ["native", "draft", "handoff"] {
        c.draft = mode
        c.submit()
        try await until(c, mode) { !c.running && c.lines.last?.text == mode }
        precondition(above(c.contextUsed, c.contextMax))
        switch mode {
        case "native": defaults.set(0, forKey: CompactionPolicy.key)
        case "draft": c.draft = "保留草稿"
        default:
          d.draft = "phone"
          d.submit()
          try await until(c, "phone turn") { c.running && c.lines.last?.text == "phone" }
        }
        try await Task.sleep(for: .milliseconds(1300))
        if mode == "handoff" {
          precondition(c.running && d.running && !c.automaticCompaction)
          try gate("phoneDone")
          try await until(d, "phone done") { !c.running && !d.running }
        } else {
          precondition(!c.running && c.lines.last?.text == mode)
          if mode == "draft" { precondition(c.draft == "保留草稿") }
        }
        defaults.removeObject(forKey: CompactionPolicy.key)
      }
      print("PASS disabling before dispatch, draft preservation and phone handoff")
    #endif
    try await fullAccessApprovals()
  }

  static func fullAccessApprovals() async throws {
    let chat = Chat(.codex, nil, cwd)
    defer { chat.close() }
    await chat.open()
    guard chat.ready, chat.rpc.shared else { throw Issue("open approval chat: " + chat.error) }
    chat.mode = .workspace
    // Approving once must not silence the same rule on the next turn.
    for allow in [false, true, false] {
      chat.draft = allow ? "Allow once" : "Decline"
      chat.submit()
      try await until(chat, "workspace approval") { !chat.requests.isEmpty || !chat.running }
      guard chat.requests.count == 1, let request = chat.requests.first,
        request.yes != nil, request.detail.contains("tandem-%s")
      else { throw Issue("Missing workspace approval: " + chat.error) }
      chat.respond(request, allow: allow)
      try await until(chat, "workspace resolution") { !chat.running && chat.requests.isEmpty }
      precondition(chat.lastStatus == "completed")
    }
    // Change modes on the same thread. The fixture checks the actual command outputs.
    chat.mode = .fullAccess
    for label in ["Command requiring confirmation", "Ordinary command"] {
      chat.draft = label
      chat.submit()
      try await until(chat, label) { !chat.running || !chat.requests.isEmpty }
      guard chat.requests.isEmpty && chat.lastStatus == "completed" else {
        throw Issue("Unexpected approval or failure in full access: " + label)
      }
    }
    print("PASS workspace one-time approvals and full access without command prompts")
  }

  static func imageSteers() async throws {
    let chat = Chat(.codex, nil, cwd)
    defer { chat.close() }
    await chat.open()
    guard chat.ready, chat.rpc.shared else { throw Issue("open image chat: " + chat.error) }
    chat.draft = "Compare these"
    chat.submit()
    try await until(chat, "image turn") { chat.lines.last?.text == "ready" }
    let turn = chat.activeTurn
    let red = Data(base64Encoded:
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC")!
    let blue = Data(base64Encoded:
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgYPgPAAEDAQAIicLsAAAAAElFTkSuQmCC")!
    for (data, text, name, reply) in [(red, "", "red", "one"), (blue, "第二张", "blue", "two")] {
      chat.draft = text
      chat.photos = [Attachment(data: data)]
      guard chat.canSupplement else { throw Issue("Cannot steer with \(name) image") }
      chat.supplement()
      precondition(chat.draft.isEmpty && chat.photos.isEmpty)
      // Edit again before the asynchronous write can read the composer.
      let unsent = Attachment(data: data == red ? blue : red)
      chat.draft = "保留草稿"
      chat.photos = [unsent]
      try await until(chat, "steer receipt") { !chat.awaitingSupplement }
      guard chat.activeTurn == turn, chat.supplementNotice.isEmpty else {
        throw Issue("Image steer failed for \(name): " + chat.supplementNotice)
      }
      precondition(chat.draft == "保留草稿" && chat.photos.map(\.id) == [unsent.id])
      try gate(name, data)
      try await until(chat, "image reply") { chat.lines.last?.text == reply }
    }
    try await until(chat, "image completion") { !chat.running }
    let page = try await HistoryPage.read(chat.rpc, id: chat.sessionID)
    precondition(page.turnIDs == [turn] && chat.lastTurnID == turn && chat.lastStatus == "completed")
    for lines in [chat.lines, page.lines] {
      let users = lines.filter { $0.kind == .user }
      precondition(users.allSatisfy { $0.id.hasPrefix(turn + "/") })
      precondition(users.map(\.text) == ["Compare these", "", "第二张"])
      precondition(users.map { $0.photos.map(\.data) } == [[], [red], [blue]])
    }
    print("PASS image-only and captioned steers stay in one shared turn")
  }
}
