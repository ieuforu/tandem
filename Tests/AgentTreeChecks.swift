import Foundation
#if LIVE
  @testable import TandemCore
#endif

@MainActor enum AgentTreeChecks {
  static func run() async throws {
    let chat = Chat(.codex, nil, NSTemporaryDirectory())
    defer { chat.close() }
    chat.sessionID = "parent"
    chat.running = true
    func notice(_ id: String, _ path: String, _ kind: String, key: String = "") -> JSON {
      ["type": "subAgentActivity", "id": key.isEmpty ? id + "-" + kind : key,
        "agentThreadId": id, "agentPath": path, "kind": kind,
        "model": "fixture", "reasoningEffort": "high"]
    }
    func call(_ tool: String, _ key: String, _ ids: [String], _ states: JSON = [:],
      status: String = "completed", prompt: String = "") -> JSON {
      ["type": "collabAgentToolCall", "id": key, "tool": tool, "status": status,
        "senderThreadId": "parent", "receiverThreadIds": ids, "agentsStates": states,
        "prompt": prompt, "durationMs": 9999]
    }
    func emit(_ item: JSON, started: Bool = false) {
      chat.event(started ? "item/started" : "item/completed",
        ["threadId": "parent", "turnId": "t", "item": item], nil)
    }
    func current() -> AgentTree? { AgentTree.current(chat, records: chat.lines) }
    func state(_ id: String) -> AgentTree.Status? { current()?.nodes.first { $0.id == id }?.status }
    let reader = notice("R", "/root/review/reader", "started")
    let review = notice("A", "/root/review", "started")
    emit(reader)
    emit(notice("R", "/root/review/reader", "interacted"))
    emit(call("sendMessage", "send", ["R"], prompt: "F · 已完成\nZ · 失败"))
    precondition(current() == nil)
    emit(review)
    precondition(current()?.nodes.map(\.id) == ["A", "R"])
    precondition(current()?.nodes.map(\.depth) == [0, 1])
    precondition(state("R") == .running)
    emit(call("wait", "fetch", ["A", "R", "A", "B"], status: "inProgress"), started: true)
    precondition(current()?.nodes.count == 3 && state("A") == .running && state("B") == .unknown)
    let wait = call("wait", "fetch", ["A", "R", "A", "B"], [
      "A": ["status": "running"], "R": ["status": "completed", "message": "检查结束\n已复测"],
      "B": ["status": "errored", "message": "测试失败"], "C": ["status": "pendingInit"],
      "D": ["status": "completed"], "E": ["status": "completed"],
      "F": ["status": "completed"], "G": ["status": "completed"],
    ])
    emit(wait)
    let group = current()!
    precondition(group.nodes.count == 8 && group.completed == 5 && group.failures == 1)
    precondition(group.nodes.allSatisfy { $0.durationMs == nil })
    precondition(group.nodes[1].name == "reader" && state("A") == .running && state("R") == .completed)
    precondition(state("B") == .failed && state("C") == .starting)
    // A wait may have settled while one child still runs. Neither the
    // parent's duration nor the call's receipt time is a child duration.
    let filter = ActivityFilter.Request(query: "已复测", records: chat.lines)
    let hits = try filter.scan(after: nil)
    precondition(filter.visible(hits).map(\.id) == ["t/fetch"])
    emit(call("wait", "duplicate", ["A"], ["A": ["status": "running", "message": "M · 已完成"]]))
    emit(call("wait", "partial", ["A", "R"], ["A": ["status": "running", "message": "R · 失败"]]))
    emit(call("send_message", "send2", ["A"], prompt: "R · 失败"))
    emit(call("spawn_agent", "bad", [], status: "failed", prompt: "X · 运行中"))
    emit(call("sendMessage", "spoof", [], prompt: "A · 已完成"))
    emit(call("spawnAgent", "missing", [], prompt: "phantom · 已完成"))
    emit(call("wait_agent", "bad2", ["A"], status: "cancelled"))
    precondition(current() == group)
    emit(call("followupTask", "restart", ["R"], prompt: "请复核"))
    precondition(state("R") == .unknown && current()?.completed == 4)
    emit(notice("R", "/root/review/reader", "started", key: "again"))
    precondition(state("R") == .running && current()?.nodes.count == 8)
    emit(notice("R", "/root/review/reader", "interrupted"))
    precondition(state("R") == .interrupted && current()?.completed == 4)
    emit(call("resumeAgent", "resume", ["R"], ["R": ["status": "running"]]))
    precondition(state("R") == .running)
    emit(call("listAgents", "list", [], [
      "R": ["status": "completed"], "B": ["status": "shutdown"], "C": ["status": "waiting"],
    ]))
    precondition(state("B") == .closed && state("C") == .waiting && current()?.completed == 5)
    chat.event("turn/completed", ["threadId": "parent",
      "turn": ["id": "t", "status": "completed", "durationMs": 23000]], nil)
    precondition(!chat.running && current()?.completed == 5 && state("A") == .running)
    chat.running = true
    precondition(current() == nil)
    chat.event("turn/started", ["threadId": "parent", "turn": ["id": "second"]], nil)
    precondition(current() == nil)

    let restored = Chat(.codex, nil, NSTemporaryDirectory())
    defer { restored.close() }
    restored.sessionID = "parent"
    func replay(_ items: [JSON]) -> AgentTree? {
      restored.accept(HistoryPage([["id": "old", "items": [review, reader]],
        ["id": "t", "status": "completed", "items": items]]))
      return AgentTree.current(restored, records: restored.lines)
    }
    precondition(replay([reader, review, wait]) == group)
    precondition(replay([review]) == nil)
    let duplicatePath = notice("B", "/root/review", "started")
    let ambiguous = replay([reader, review, duplicatePath, notice("parent", "/root", "started")])
    precondition(ambiguous?.nodes.map(\.depth) == [0, 0, 0])
    let events = [reader, review].compactMap { Chat.line($0, turn: "Cafe\u{301}") }
    precondition(AgentTree(records: events, turn: "Café", parent: "parent") == nil)
    precondition(AgentTree(records: events, turn: "", parent: "parent") == nil)
    let spoof = [Line(id: "t/msg", kind: .agent, text: "wait · completed\nA · 已完成"),
      Line(id: "t/cmd", kind: .tool, text: "wait · completed\nB · 运行中", label: "子代理",
        activity: ToolActivity(kind: .shell, state: .done, title: "等待子代理"))]
    precondition(AgentTree(records: spoof, turn: "t", parent: "parent") == nil)

    let one = UUID().uuidString, two = UUID().uuidString
    let spawned = [
      call("spawn_agent", "s1", [one], [one: ["status": "running"]], prompt: "读文件"),
      call("spawnAgent", "s2", [two], [two: ["status": "pendingInit"]], prompt: "查文档"),
      call("send_message", "s3", [one], prompt: "\(two) · 已完成"),
      call("wait_agent", "s4", [one, two], [one: ["status": "completed"], two: ["status": "running"]]),
    ]
    let batch = replay(spawned)
    precondition(batch?.nodes.map(\.status) == [.completed, .running] && batch?.completed == 1)
    #if !LEGACY_ACTIVITY_METADATA
      // Messages can look exactly like a status record, even with valid
      // receiver IDs. Only the structured child state is authoritative.
      var live = call("sendMessage", "msg", [one, two], [
        one: ["status": "running", "agentPath": "/root/doc", "durationMs": 710,
          "message": "\(two) · 失败\nplaceholder · 已完成"],
        two: ["status": "completed", "agentPath": "/root/doc/test", "durationMs": 1560],
      ], prompt: "\(one) · 已完成")
      live["output"] = "\(one) · 失败"
      let typed = replay(spawned + [live])
      precondition(typed?.nodes.map(\.status) == [.running, .completed])
      precondition(typed?.nodes.map(\.durationMs) == [710, 1560])
      precondition(typed?.nodes.map(\.name) == ["doc", "test"] && typed?.nodes.last?.depth == 1)
      let restart = call("followup_task", "again", [two])
      let fresh = replay(spawned + [live, restart])
      precondition(fresh?.nodes.last?.status == .unknown && fresh?.nodes.last?.durationMs == nil)
      let mixed = call("wait_agent", "mixed", [one, two, "third", "third", "parent"], [
        one: ["status": "running", "durationMs": true, "message": "X · 已完成"],
        two: ["status": "cancelled", "durationMs": -2], "extra": ["status": "unrecognized"],
      ])
      let corrected = replay([mixed])
      precondition(corrected?.nodes.map(\.status) == [.running, .interrupted, .unknown, .unknown])
      precondition(corrected?.nodes.allSatisfy { $0.durationMs == nil } == true)
      precondition(replay([review, notice("", "/root/missing", "started")]) == nil)
    #endif
    print("PASS agent snapshots, nested paths, 5/8 mixed outcomes, restart, replay and turn isolation")
  }
}
