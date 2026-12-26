import AppKit
import Combine

@main struct HistoryTest {
  @MainActor static func main() async throws {
    signal(SIGPIPE, SIG_IGN)
    let old = ProcessInfo.processInfo.environment
    guard let path = old["CODEX_HOME"], path.hasSuffix("/fixture") else { exit(1) }
    let id = "019b5e88-5123-751b-8de8-123456789012"
    let d = URL(fileURLWithPath: path).appendingPathComponent("sessions/2026/12/25")
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    let t = "2026-12-25T10:00:00.000Z"
    var data = Data()
    func emit(_ type: String, _ payload: JSON) throws {
      data.append(
        try JSONSerialization.data(withJSONObject: [
          "timestamp": t, "type": type, "payload": payload,
        ]))
      data.append(10)
    }
    try emit(
      "session_meta",
      [
        "id": id, "timestamp": t, "cwd": "/tmp", "originator": "codex_cli_rs",
        "cli_version": "0.130.0", "source": "cli", "model_provider": "openai",
      ])
    func record(_ i: Int) throws {
      let tid = "019b5e88-5123-751b-8de8-12345678" + String(format: "%04d", i)
      try emit("event_msg", ["type": "task_started", "turn_id": tid])
      try emit(
        "response_item",
        [
          "type": "message", "role": "user",
          "content": [["type": "input_text", "text": "Test \(i)"]],
        ])
      try emit(
        "event_msg",
        [
          "type": "user_message", "message": "Test \(i)", "images": [], "local_images": [],
          "text_elements": [],
        ])
      try emit(
        "response_item",
        [
          "type": "message", "role": "assistant",
          "content": [["type": "output_text", "text": "Answer \(i)"]],
        ])
      try emit("event_msg", ["type": "agent_message", "message": "Answer \(i)"])
      try emit(
        "event_msg", ["type": "task_complete", "turn_id": tid, "last_agent_message": "Answer \(i)"])
    }
    for i in 0..<100 { try record(i) }
    let log = d.appendingPathComponent("rollout-2026-12-25T10-00-00-" + id + ".jsonl")
    try data.write(to: log)
    let c = Chat(.codex, Session(id: id, title: "Test", cwd: "/tmp"), "/tmp")
    defer { c.close() }
    let start = DispatchTime.now().uptimeNanoseconds
    var elapsed = 0.0
    let token = c.transcript.$value.sink { _ in
      if elapsed == 0 && !c.lines.isEmpty {
        elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
      }
    }
    await c.open()
    print(
      "first page", c.ready, c.error, c.lines.count, c.lines.first?.text ?? "-",
      c.lines.last?.text ?? "-", elapsed, "ms", c.lastStatus)
    token.cancel()
    guard c.ready, c.lines.count == 16, c.lines.first?.text == "Test 92",
      c.lines.last?.text == "Answer 99", !c.earlier.isEmpty
    else { exit(2) }
    await c.older()
    let cursor = c.earlier
    precondition(!cursor.isEmpty && c.lines.count == 48)
    let latest = try await HistoryPage.read(c.rpc, id: id)
    c.accept(latest)
    precondition(c.earlier == cursor && c.lines.count == 48)
    var n = 1
    while !c.earlier.isEmpty && n < 9 {
      await c.older()
      guard c.olderError.isEmpty else {
        print(c.olderError)
        exit(3)
      }
      n += 1
    }
    print("history", c.lines.count, n)
    guard c.lines.count == 200, Set(c.lines.map(\.id)).count == 200 else { exit(4) }
    for i in 0..<100 {
      precondition(c.lines[i * 2].text == "Test \(i)" && c.lines[i * 2 + 1].text == "Answer \(i)")
    }
    c.accept(HistoryPage([]))
    precondition(c.lines.count == 200)
    @MainActor func waitFor(_ condition: () -> Bool) async throws {
      for _ in 0..<240 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(30))
      }
      throw Issue("test timed out, state=\(c.link) error=\(c.error)")
    }
    var alerts = [String]()
    c.changed = { alerts.append($0) }
    c.draft = "保留的草稿"
    c.setEffort("xhigh")
    c.mode = .workspace
    c.running = true
    let next = "019b5e88-5123-751b-8de8-123456780100"
    c.activeTurn = next
    let oldRPC = c.rpc
    c.event(
      "item/agentMessage/delta",
      [
        "threadId": id, "turnId": next, "itemId": "live", "delta": "Answer ",
      ], nil)
    c.event(
      "item/agentMessage/delta",
      [
        "threadId": id, "turnId": next, "itemId": "live", "delta": "10",
      ], nil)
    // Only the fixture app-server is interrupted. No prompts are sent.
    oldRPC.process.terminate()
    try await waitFor { !c.ready }
    precondition(c.lines.last?.text == "Answer 10" && c.lastStatus == "unknown")
    precondition(alerts == ["结果待确认"] && !c.canSend)
    try record(100)
    try data.write(to: log, options: .atomic)
    try await waitFor { c.ready }
    precondition(c.lines.count == 202 && c.lines.first?.text == "Test 0")
    precondition(c.lines.last?.text == "Answer 100" && c.earlier.isEmpty)
    precondition(c.lastStatus == "completed" && alerts == ["结果待确认", "已完成"])
    precondition(c.effort == "xhigh" && c.mode == .workspace && c.draft == "保留的草稿")
    oldRPC.onLoss?("late")
    precondition(c.ready && c.rpc !== oldRPC && !c.attached && !c.running)
    print("PASS real CLI disconnect, no replay, final turn verified, 202 items and draft preserved")
    // Force the first read to have no overlap with the loaded tail.
    for i in 101...115 { try record(i) }
    try data.write(to: log, options: .atomic)
    c.reconcile(force: true)
    try await waitFor { c.link != .refreshing }
    print("synced", c.lines.count, c.lines.last?.text ?? "", c.link)
    precondition(c.lines.count == 232 && c.lines.last?.text == "Answer 115")
    precondition(c.lines[202].text == "Test 101" && c.earlier.isEmpty)
    // The previous turn really exists but does not prove the interrupted task ended.
    c.running = true
    c.activeTurn = "019b5e88-5123-751b-8de8-123456780116"
    c.rpc.lost()
    try await waitFor { c.link == .reconnecting(2) }
    precondition(!c.ready && c.lastStatus == "unknown" && alerts.last == "结果待确认")
    try record(116)
    try data.write(to: log, options: .atomic)
    c.retryReading()
    try await waitFor { c.ready }
    precondition(c.lines.count == 234 && c.lines.last?.text == "Answer 116")
    precondition(c.lastStatus == "completed" && alerts.last == "已完成")
    print("PASS previous completion ignored, manual reconnect recovered exact turn")
    let oldRevision = c.revision
    c.reconcile(force: true)
    try await waitFor { c.link != .refreshing }
    precondition(c.revision == oldRevision)
    c.reconcile(force: true)
    c.running = true
    c.activeTurn = "fake"
    func delta(_ text: String) {
      c.event(
        "item/agentMessage/delta",
        ["threadId": id, "turnId": "fake", "itemId": "reply", "delta": text], nil)
    }
    let rev = c.revision
    for _ in 0..<1000 { delta("中") }
    try await Task.sleep(for: .milliseconds(48))
    let count = c.lines.last?.text.count ?? 0
    let commits = c.revision - rev
    precondition(count == 1000 && commits <= 2, "after 48 ms, got \(count) characters in \(commits) commits")
    print("PASS 1000 deltas after 48ms, commits", commits)
    delta("end")
    c.event(
      "item/completed",
      [
        "threadId": id, "turnId": "fake",
        "item": ["id": "reply", "type": "agentMessage", "text": "final"],
      ], nil)
    delta("late text")
    c.event(
      "item/started",
      [
        "threadId": id, "turnId": "fake",
        "item": ["id": "reply", "type": "agentMessage", "text": ""],
      ], nil)
    c.event(
      "turn/completed", ["threadId": id, "turn": ["id": "fake", "status": "completed"]], nil)
    try await Task.sleep(for: .milliseconds(40))
    precondition(c.lines.last?.text == "final" && c.lastStatus == "completed")
    c.running = true
    c.event(
      "turn/completed", ["threadId": id, "turn": ["id": "fake", "status": "completed"]], nil)
    precondition(c.running)
    c.activeTurn = "unknown-turn"
    c.rpc.lost()
    precondition(c.lastStatus == "unknown")
    try await Task.sleep(for: .milliseconds(1650))
    precondition(!c.ready && c.lastStatus == "unknown" && alerts.last == "结果待确认")
    c.close()
    precondition(c.lines.last?.text == "final")
    print("PASS gap recovery, stale reads, late events, no false completion, retry cancellation")
    let partial = Chat(.codex, nil, "/tmp")
    partial.lines = [Line(id: "active/a", kind: .agent, text: "完整的消息")]
    let item: JSON = ["id": "a", "type": "agentMessage", "text": "完整"]
    partial.accept(HistoryPage([["id": "active", "status": "inProgress", "items": [item, item]]]))
    precondition(partial.lines.count == 1 && partial.lines[0].text == "完整的消息")
    partial.close()
    let quota: JSON = ["status": "failed", "error": ["codexErrorInfo": "usageLimitExceeded"]]
    precondition(TurnResult.codex(quota).message.contains("额度"))
    precondition(
      TurnResult.acp("cancelled").status == "interrupted" && TurnResult.acp("").status == "unknown")
    // Drop an unconnected fixture before the submission task can start.
    let unsent = Chat(.codex, nil, "/tmp")
    unsent.ready = true
    unsent.draft = "fixture"
    unsent.submit()
    unsent.rpc.lost()
    unsent.close()
    await Task.yield()
    precondition(unsent.draft == "fixture" && !unsent.running && !unsent.rpc.process.isRunning)
    let a = Chat(.agy, nil, "/tmp")
    for _ in 0..<1000 {
      a.event(
        "session/update",
        [
          "update": [
            "sessionUpdate": "agent_message_chunk",
            "content": ["type": "text", "text": "🐈"] as JSON,
          ] as JSON
        ], nil)
    }
    a.finish()
    precondition(a.lines.count == 1 && a.lines[0].text.count == 1000)
    print("PASS paging, empty snapshot, batched delta, completed event, ACP")
  }
}
