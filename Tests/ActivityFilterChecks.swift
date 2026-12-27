import Foundation

enum ActivityFilterChecks {
  @MainActor private static func checkAgents() throws {
    let chat = Chat(.codex, nil, "/tmp")
    defer { chat.close() }
    chat.running = true
    chat.sessionID = "parent"
    func emit(_ item: JSON, started: Bool = false) {
      chat.event(started ? "item/started" : "item/completed",
        ["threadId": "parent", "turnId": "t", "item": item], nil)
    }
    let started: JSON = [
      "type": "subAgentActivity", "id": "one", "agentPath": "/root/reader",
      "agentThreadId": "B", "kind": "started", "model": "test-model", "reasoningEffort": "high",
    ]
    emit(started)
    let row = chat.lines[0]
    precondition(row.activityTitle.contains("reader") && row.activityTitle.contains("已启动"))
    precondition(row.text.contains("test-model") && row.text.contains("high"))
    var wait: JSON = [
      "type": "collabAgentToolCall", "id": "two", "tool": "wait", "status": "inProgress",
      "senderThreadId": "parent", "receiverThreadIds": ["B", "A", "B"], "agentsStates": JSON(),
    ]
    emit(wait, started: true)
    precondition(chat.lines[1].activity?.state == .active && chat.lines[1].activityTitle == "等待 2 个子代理")
    let live = ActivityDigest(chat.lines, running: true)
    precondition(live.icon == "person.2" && live.live == "正在等待 2 个子代理…" && live.title == row.activityTitle)
    func checkPhase(_ expected: ReplyState, badge: Bool) {
      let phase = ReplyState.current(chat)
      precondition(phase == expected && phase.showsBadge(liveTool: true) == badge)
      let summary = ActivityDigest(chat.lines, running: phase.tracks(chat.lines[1].activityKind))
      precondition(summary.live == live.live && summary.unresolved == 0)
    }
    checkPhase(.working, badge: false)
    chat.event("item/tool/requestUserInput", ["threadId": "parent", "turnId": "t", "isBlocking": true,
      "questions": [["id": "scope", "question": "复测范围？"]]], "ask")
    checkPhase(.question, badge: true)
    chat.event("item/commandExecution/requestApproval",
      ["threadId": "parent", "turnId": "t", "command": "swift test"], "approve")
    chat.event("serverRequest/resolved", ["threadId": "parent", "requestId": "ask"], nil)
    checkPhase(.approval, badge: true)
    precondition(!ReplyState.approval.tracks(.shell))
    chat.event("serverRequest/resolved", ["threadId": "parent", "requestId": "approve"], nil)
    checkPhase(.working, badge: false)
    precondition(!ReplyState.stopped.tracks(.collaboration) && !ReplyState.done.showsBadge(liveTool: false))
    print("PASS live agent waits remain visible alongside questions and approvals")
    wait["status"] = "completed"
    wait["agentsStates"] = [
      "A": ["status": "errored", "message": "编译失败"],
      "B": ["status": "completed", "message": "修正了 e\u{301}\n"],
      "C": ["status": "running"],
    ]
    emit(wait)
    precondition(chat.lines.count == 2)
    let result = chat.lines[1]
    // A completed wait can return an error from a child, or a still-running peer.
    precondition(result.activity?.state == .done && result.activityTitle.contains("1 个异常"))
    precondition(result.text.contains("B · 已完成\n修正了 e\u{301}\n"))
    precondition(result.text.contains("A · 失败\n编译失败") && result.text.contains("C · 运行中"))
    precondition(result.text.range(of: "B ·")!.lowerBound < result.text.range(of: "A ·")!.lowerBound)
    let digest = ActivityDigest(chat.lines, running: false)
    precondition(digest.live == nil && digest.title.contains("2 条子代理动态") && digest.title.contains("1 个异常"))
    let page = HistoryPage([["id": "t", "status": "completed", "items": [started, wait]]])
    precondition(page.lines.elementsEqual(chat.lines) { $0.sameContent(as: $1) })
    for (term, id) in [("reader", "t/one"), ("编译失败", "t/two"), ("等待", "t/two")] {
      let search = ActivityFilter.Request(query: term, records: page.lines)
      let hits = try search.scan(after: nil)
      precondition(search.visible(hits).map(\.id) == [id])
    }
    let spawn = Chat.line(["type": "collabAgentToolCall", "tool": "spawnAgent",
      "prompt": "仔细检查\n  保留缩进", "status": "failed", "error": ["message": "失败详情"]], turn: "t")!
    precondition(spawn.activity?.state == .failed && spawn.text.contains("仔细检查\n  保留缩进"))
    precondition(spawn.text.contains("失败详情") && !spawn.activityTitle.contains("仔细检查"))
    print("PASS subagent activity, mixed wait outcomes, stable replay and searchable details")
  }

  @MainActor static func run() async throws {
    try checkAgents()
    typealias Request = ActivityFilter.Request
    let text = String(repeating: "compile\n", count: 225_000) + "café 🧪\r\n"
    let run = ToolActivity(kind: .shell, state: .active, actions: [.command])
    let first = Line(id: "a", kind: .tool, text: "git status\n" + text, label: "终端 · running", activity: run)
    let other = Line(id: "b", kind: .tool, text: "swift test\n", label: "终端 · running", activity: run)
    var rows = [first, other]
    func request(_ query: String) -> Request { Request(query: query, records: rows) }
    var search = ActivityFilter()
    let initial = request("Cafe\u{301}")
    search.submit(initial)
    let generation = search.generation
    let found = try await readProject { try initial.scan(after: nil) }
    for _ in 0..<40 {
      rows[0].text += "more\n"
      search.submit(request(initial.query))
      precondition(search.generation == generation)
    }
    search.receive(found, generation: generation)
    let current = request(initial.query)
    let visible = current.visible(search.matches)
    precondition(search.pending == current && visible.count == 1 && visible[0].id == "a")
    precondition(SourceText.identical(visible[0].text, rows[0].text))
    rows[1].text += "CAFÉ"
    let next = request(initial.query)
    search.submit(next)
    let both = try await readProject { try next.scan(after: found) }
    search.receive(both, generation: generation)
    precondition(search.pending == nil && next.visible(search.matches).map(\.id) == ["b", "a"])
    rows.swapAt(0, 1)
    let reordered = request(initial.query)
    precondition(reordered != next && reordered.visible(search.matches).map(\.id) == ["a", "b"])
    rows[0].text = "replaced"
    let corrected = request(initial.query)
    precondition(corrected.visible(search.matches).map(\.id) == ["a"])
    let checked = try await readProject { try corrected.scan(after: both) }
    precondition(corrected.visible(checked).map(\.id) == ["a"])
    print("PASS Activity search during continuous output, exact copy source, reordering and replacement")

    let title = request("运行 gIt")
    search.submit(title)
    let pending = search.generation
    let git = try await readProject { try title.scan(after: checked) }
    precondition(title.visible(git).map(\.id) == ["a"])
    let label = request("终端")
    search.submit(label)
    precondition(search.matches == nil && search.generation != pending)
    search.receive(git, generation: pending)
    precondition(search.matches == nil && search.pending == label && label.visible(git).isEmpty)
    let all = try await readProject { try label.scan(after: git) }
    precondition(label.visible(all).count == 2)
    let active = search.generation
    let blank = request("")
    search.submit(blank)
    search.receive(all, generation: active)
    precondition(search.matches == nil && search.pending == nil && blank.visible(nil).count == 2)
    print("PASS Activity title and label matching, clearing search and rejecting stale results")
  }
}
