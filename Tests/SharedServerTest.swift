import Foundation

@main @MainActor struct SharedServerTest {
  static let cwd = ProcessInfo.processInfo.environment["CODEX_HOME"]!
  static func gate(_ name: String) throws {
    try Data().write(to: URL(fileURLWithPath: cwd + "/" + name))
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
    let b = Chat(.codex, session, cwd)
    defer { b.close() }
    b.draft = "保留草稿"
    await b.open()
    guard b.running, b.ready, b.activeTurn == a.activeTurn, !b.activeTurn.isEmpty else {
      throw Issue("join B: \(b.error), status=\(b.lastStatus)")
    }
    try await until(b, "resume prefix") { b.lines.last?.text == "第一段" }
    try gate("middle")
    for peer in [a,b] {
      try await until(peer, "live delta") { peer.lines.last?.text == "第一段 / 第二段" }
    }
    print("PASS same thread, turn, snapshot and live text")
    a.close()
    let turn = b.activeTurn
    b.rpc.lost()
    precondition(!b.ready)
    try await until(b, "reconnect") { b.ready && b.running && b.activeTurn == turn }
    try await until(b, "recovered text") { b.lines.last?.text == "第一段 / 第二段" }
    print("PASS automatic reconnect to the same active turn after both clients disconnect")
    try gate("finish")
    try await until(b, "disconnect A") { !b.running }
    precondition(b.lines.filter { $0.kind == .agent }.map(\.text) == ["第一段 / 第二段 / 第三段"])
    precondition(b.draft == "保留草稿")
    print("PASS no replayed draft, B continues after A closes")
    let c = Chat(.codex, session, cwd)
    defer { c.close() }
    await c.open()
    guard c.ready, !c.running else { throw Issue("idle join C: " + c.error) }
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
  }
}
