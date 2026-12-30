import Foundation

@MainActor struct ContextExactChecks {
  static func run() async throws {
    let root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("fixture")
    precondition(ProcessInfo.processInfo.environment["CODEX_HOME"] == root.path)
    let logs = root.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
    let log = logs.appendingPathComponent(UUID().uuidString + ".jsonl")
    defer { try? FileManager.default.removeItem(at: log) }
    let last = ["input_tokens": 101, "cached_input_tokens": 99, "output_tokens": 8,
      "reasoning_output_tokens": 3, "total_tokens": 109]
    let info: JSON = ["last_token_usage": last, "model_context_window": 777,
      "total_token_usage": ["input_tokens": 1000, "output_tokens": 500, "total_tokens": 1500]]
    let payload: JSON = ["type": "token_count", "info": info]
    func row(_ type: String, _ fields: JSON) throws -> Data {
      try JSONSerialization.data(withJSONObject: ["type": type, "payload": fields] as JSON,
        options: .sortedKeys) + Data([10])
    }
    let header = try row("session_meta", ["id": "demo"])
    let sample = try row("event_msg", payload)
    try (header + sample).write(to: log)
    precondition(HistoricUsage.latest(log.path, sessionID: "other") == nil)

    func open(onModels: @escaping (Chat) -> Void = { _ in }) async -> Chat {
      let chat = Chat(.codex, Session(id: "demo", title: "test", cwd: root.path), root.path)
      RPC.nextReader = { [weak chat] method, _ in
        switch method {
        case "thread/turns/list":
          let item: JSON = ["type": "agentMessage", "id": "a", "text": "done"]
          return ["page": HistoryPage([["id": "t", "status": "completed", "items": [item]]])]
        case "thread/read": return ["thread": ["id": "demo", "path": log.path]]
        case "model/list":
          if let chat { onModels(chat) }
          return ["data": [JSON]()]
        default: throw Issue("Unexpected RPC " + method)
        }
      }
      await chat.open()
      precondition(chat.ready && chat.contextLogPath == log.path)
      return chat
    }

    let chat = await open()
    defer { chat.close() }
    for _ in 0..<200 where chat.contextDetails == nil { try await Task.sleep(for: .milliseconds(5)) }
    precondition(chat.contextUsed == 109 && chat.contextMax == 777 && chat.tokenTotal == 1500)
    precondition(chat.contextDetails == ContextTokenDetails(input: 101, output: 8, cached: 99, reasoning: 3))

    let live: JSON = ["last": ["inputTokens": 21, "outputTokens": 4, "cachedInputTokens": 0,
      "reasoningOutputTokens": 2, "totalTokens": 25], "modelContextWindow": 999]
    let method = "thread/tokenUsage/updated"
    let racing = await open { $0.rpc.emit(method, ["tokenUsage": live]) }
    defer { racing.close() }
    try await Task.sleep(for: .milliseconds(50))
    precondition(racing.contextUsed == 25 && racing.contextMax == 999 && racing.tokenTotal == nil)
    precondition(racing.contextDetails == ContextTokenDetails(input: 21, output: 4, cached: 0, reasoning: 2))
    let partial: JSON = ["last": ["inputTokens": -1, "cachedInputTokens": true, "outputTokens": 0,
      "reasoningOutputTokens": 2.5] as JSON, "total": ["inputTokens": 42, "totalTokens": 76]]
    chat.rpc.emit(method, ["tokenUsage": partial])
    precondition(chat.tokenTotal == 76 && chat.contextUsed == nil)
    precondition(chat.contextDetails == ContextTokenDetails(input: nil, output: 0, cached: nil, reasoning: nil))
    chat.rpc.emit(method, ["tokenUsage": ["total": ["inputTokens": 10, "totalTokens": 15]]])
    precondition(chat.contextDetails == nil && chat.tokenTotal == 15)
    for bad: Any in [true, -1, 2.5, "4", NSNull()] {
      let invalid: JSON = ["last": ["totalTokens": bad], "modelContextWindow": bad,
        "total": ["totalTokens": bad]]
      chat.rpc.emit(method, ["tokenUsage": invalid])
      precondition(chat.contextUsed == nil && chat.contextMax == nil && chat.tokenTotal == nil)
    }
    let zero: JSON = ["last": ["totalTokens": 0], "modelContextWindow": 0, "total": ["totalTokens": 0]]
    chat.rpc.emit(method, ["tokenUsage": zero])
    precondition(chat.contextUsed == 0 && chat.contextMax == nil && chat.tokenTotal == 0)

    chat.readSettings(["id": "other", "path": "different"])
    chat.readSettings(["id": "demo"])
    precondition(chat.contextLogPath == log.path)
    chat.readSettings(["id": "demo", "path": NSNull()])
    precondition(chat.contextLogPath.isEmpty)
    chat.rpc.emit(method, ["tokenUsage": live])
    chat.readSettings(["id": "demo", "path": log.path])
    precondition(chat.contextDetails?.input == 21 && chat.contextLogPath == log.path)
    chat.invalidateLogin()
    chat.rpc.emit(method, ["tokenUsage": live])
    chat.readSettings(["id": "demo", "path": log.path])
    precondition(chat.contextDetails == nil && chat.contextLogPath.isEmpty && chat.tokenTotal == nil)
    racing.sessionID = "é"
    racing.event(method, ["threadId": "e\u{301}", "tokenUsage": live], nil)
    precondition(racing.contextDetails == nil && racing.contextLogPath.isEmpty && racing.contextUsed == nil)

    for fresh in [true, false] {
      let c = Chat(.codex, nil, root.path)
      defer { c.close() }
      if !fresh { c.sessionID = "demo" }
      c.ready = true
      c.rpc.read = { method, _ in
        if method == (fresh ? "thread/start" : "thread/resume") {
          return ["thread": ["id": "demo", "path": log.path]]
        }
        precondition(method == "turn/start")
        return ["turn": ["id": "t", "status": "inProgress"]]
      }
      c.draft = "fixture"
      c.submit()
      for _ in 0..<200 where !c.attached { try await Task.sleep(for: .milliseconds(5)) }
      precondition(c.attached && c.contextLogPath == log.path && c.contextDetails == nil)
      c.readSettings(["id": "demo", "path": ""])
      precondition(c.contextLogPath.isEmpty)
    }
    let aggregate: JSON = ["total_token_usage": ["input_tokens": 900, "total_tokens": 1200]]
    let event: JSON = ["type": "token_count", "info": aggregate]
    try JSONSerialization.data(withJSONObject: ["payload": event]).write(to: log)
    let historic = HistoricUsage.latest(log.path)
    precondition(historic?.total == 1200 && historic?.used == nil && historic?.details == nil)
    precondition(HistoricUsage.latest(log.path, sessionID: "demo") == nil)
    let unscoped = await open()
    defer { unscoped.close() }
    try await Task.sleep(for: .milliseconds(50))
    precondition(unscoped.tokenTotal == nil && unscoped.contextDetails == nil)
    for size in [1, 900_000] {
      let boundary = try row("compacted", ["replacement_history": String(repeating: "a", count: size)])
      let compacted = header + sample + boundary
      try compacted.write(to: log)
      precondition(HistoricUsage.latest(log.path, sessionID: "demo") == nil)
      try (compacted + sample).write(to: log)
      precondition(HistoricUsage.latest(log.path, sessionID: "demo")?.used == 109)
    }
    let invalid: JSON = ["last_token_usage": ["total_tokens": true], "model_context_window": 0,
      "total_token_usage": ["total_tokens": -1]]
    try (header + row("event_msg", ["type": "token_count", "info": invalid])).write(to: log)
    precondition(HistoricUsage.latest(log.path, sessionID: "demo") == nil)
    let child = try row("session_meta", ["id": "child", "forked_from_id": "demo"])
    let settings = try row("event_msg", ["type": "thread_settings_applied", "thread_id": "child"])
    let replay = child + header + sample + settings
    try replay.write(to: log)
    precondition(HistoricUsage.latest(log.path, sessionID: "child") == nil)
    try (replay + sample).write(to: log)
    precondition(HistoricUsage.latest(log.path, sessionID: "child")?.used == 109)
    print("PASS exact last usage, live precedence, missing fields, account and session isolation, thread paths")
    print("PASS validated usage counters, rollout ownership, compaction boundaries and fork replay")
  }
}
