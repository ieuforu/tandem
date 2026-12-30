import Foundation

enum ActivityFilterChecks {
  @MainActor private static func checkTurnDiff() {
    let chat = Chat(.codex, nil, "/tmp")
    chat.sessionID = "parent"
    chat.draft = "继续"
    func update(_ value: Any, thread: String = "parent", turn: String = "t") {
      chat.event("turn/diff/updated", ["threadId": thread, "turnId": turn, "diff": value], nil)
    }
    func begin(_ id: String) {
      chat.running = true
      chat.event("turn/started", ["threadId": "parent", "turn": ["id": id]], nil)
      precondition(chat.turnDiff.text.isEmpty && chat.activeTurn == id)
    }
    func end(_ id: String, _ status: String) {
      chat.event("turn/completed", ["threadId": "parent", "turn": ["id": id, "status": status]], nil)
    }
    func patch(_ id: String) -> String? { chat.turnDiff.completedPatch(for: id) }
    chat.running = true
    update("unexpected")
    precondition(chat.activeTurn.isEmpty && chat.turnDiff.text.isEmpty)
    begin("t")
    let initial = "+Cafe\u{301}\r\n"
    let replaced = "+Café\r\n"
    let revision = chat.revision, commands = chat.commandOutput.value
    update(initial)
    update("", thread: "foreign")
    update("", turn: "other")
    update("", turn: "")
    update(NSNull())
    chat.event("turn/diff/updated", ["threadId": "parent", "turnId": "t"], nil)
    precondition(chat.turnDiff.text.utf8.elementsEqual(initial.utf8))
    update(replaced)
    precondition(chat.turnDiff.text.utf8.elementsEqual(replaced.utf8))
    update("")
    precondition(chat.turnDiff.text.isEmpty)
    let large = String(repeating: "+0123456789\n", count: 100_000)
    update(large)
    update(large)
    precondition(patch("t") == nil)
    precondition(chat.lines.isEmpty && chat.revision == revision && chat.commandOutput.value == commands)
    end("t", "completed")
    update("")
    chat.accept(HistoryPage([["id": "t", "status": "completed"]]))
    precondition(chat.turnDiff.text == large && !chat.running)
    chat.accept(HistoryPage([["id": "later", "status": "completed"]]))
    precondition(chat.turnDiff.text.isEmpty && patch("t") == large && patch("later") == nil)
    begin("second")
    update(initial, turn: "second")
    update(replaced, turn: "second")
    end("second", "completed")
    precondition(chat.turnDiff.text.utf8.elementsEqual(replaced.utf8))
    chat.automaticCompaction = true
    chat.running = true
    chat.event("turn/started", ["threadId": "parent", "turn": ["id": "compact"]], nil)
    update("maintenance", turn: "compact")
    end("compact", "completed")
    precondition(patch("compact") == nil && chat.turnDiff.text.utf8.elementsEqual(replaced.utf8))
    begin("third")
    update("late", turn: "second")
    precondition(chat.turnDiff.text.isEmpty && patch("second")?.utf8.elementsEqual(replaced.utf8) == true)
    update("third", turn: "third")
    end("third", "interrupted")
    precondition(chat.turnDiff.text.isEmpty && patch("third") == nil)
    begin("empty")
    update("old", turn: "empty")
    update("", turn: "empty")
    end("empty", "completed")
    begin("missing")
    end("missing", "completed")
    precondition(patch("empty") == "" && patch("missing") == nil)
    begin("Café")
    update("exact", turn: "Café")
    update("wrong", turn: "Cafe\u{301}")
    chat.event("turn/diff/updated", ["threadId": "parent", "turnId": "Café",
      "turn": ["id": "conflict"], "diff": "conflict"], nil)
    end("Cafe\u{301}", "completed")
    precondition(chat.running && chat.turnDiff.text == "exact")
    end("Café", "completed")
    precondition(patch("Café") == "exact" && patch("Cafe\u{301}") == nil)
    for id in ["failed", "stopped", "unscoped", "local"] {
      begin(id)
      update("partial", turn: id)
      switch id {
      case "failed": end(id, "failed")
      case "stopped": chat.stopping = true; end(id, "completed")
      case "unscoped": end("", "completed")
      default: chat.finish()
      }
      precondition(patch(id) == nil && chat.turnDiff.text.isEmpty)
    }
    begin("fourth")
    update("partial", turn: "fourth")
    chat.rpc.onLoss?("offline")
    precondition(chat.turnDiff.text.isEmpty && chat.draft == "继续")
    chat.accept(HistoryPage([["id": "fourth", "status": "completed"]]))
    precondition(patch("fourth") == nil && patch("t") == large)
    let reopened = Chat(.codex, nil, "/tmp")
    reopened.sessionID = chat.sessionID
    precondition(reopened.turnDiff.completedPatch(for: "t") == nil)
    reopened.close()
    begin("switch")
    update("old thread", turn: "switch")
    chat.sessionID = "other"
    chat.sessionID = "parent"
    update("stale", turn: "switch")
    end("switch", "completed")
    precondition(patch("switch") == nil && patch("t") == nil && chat.turnDiff.text.isEmpty)

    for i in 0...TurnDiff.turnLimit {
      let id = "small-\(i)"
      begin(id)
      update(id, turn: id)
      end(id, "completed")
    }
    precondition(patch("small-0") == nil && patch("small-1") == "small-1")
    let half = String(repeating: "é", count: TurnDiff.byteLimit / 4)
    for id in ["older", "newer", "oversize"] {
      begin(id)
      update(id == "oversize" ? half + half + "!" : half, turn: id)
      end(id, "completed")
    }
    precondition(patch("older") == nil && patch("newer") == half)
    precondition(patch("oversize")?.utf8.count == TurnDiff.byteLimit + 1)
    begin("account")
    precondition(patch("oversize") == nil && patch("newer") == half)
    let staleEvent = chat.rpc.onEvent
    update("before", turn: "account")
    chat.invalidateLogin()
    update("after", turn: "account")
    end("account", "completed")
    precondition(patch("account") == nil && patch("newer") == nil && chat.turnDiff.text.isEmpty)
    chat.confirmLogin()
    begin("fresh")
    update("fresh", turn: "fresh")
    staleEvent?("turn/diff/updated", ["threadId": "parent", "turnId": "fresh", "diff": "stale"], nil)
    end("fresh", "completed")
    precondition(patch("fresh") == "fresh")
    chat.close()
    precondition(patch("fresh") == nil && chat.turnDiff.text.isEmpty)
    print("PASS byte-exact live and completed patches, bounded retention, turn and account isolation")
  }

  @MainActor private static func checkPlans() {
    let chat = Chat(.codex, nil, "/tmp")
    defer { chat.close() }
    chat.sessionID = "parent"
    chat.running = true
    chat.draft = "稍后继续"
    let draft: JSON = ["step": "查找 Cafe\u{301}", "status": "completed"]
    let live: JSON = ["step": "对照结果", "status": "inProgress"]
    let next: JSON = ["step": "对照结果", "status": "pending"]
    func update(_ rows: Any, thread: String = "parent", turn: String = "t", note: String = "当前范围") {
      chat.event("turn/plan/updated", ["threadId": thread, "turnId": turn, "plan": rows, "explanation": note], nil)
    }
    update([draft])
    precondition(chat.activeTurn.isEmpty && chat.turnPlan == nil)
    chat.event("turn/started", ["threadId": "parent", "turn": ["id": "t"]], nil)
    let before = chat.commandOutput.value, revision = chat.revision
    update([draft, live, next])
    let plan = chat.turnPlan!
    precondition(plan.turn == "t" && plan.completed == 1 && plan.steps.count == 3)
    let text = "当前范围\n\n1. [已完成] 查找 Cafe\u{301}\n2. [进行中] 对照结果\n3. [待办] 对照结果"
    precondition(plan.copyText.utf8.elementsEqual(text.utf8))
    update([draft, live, next])
    update([draft], thread: "different")
    update([next], turn: "stale")
    update([["status": "unknown", "step": "无效"]])
    update([draft, ["step": " ", "status": "pending"]])
    update(NSNull())
    precondition(chat.turnPlan == plan && chat.commandOutput.value == before + 1)
    update([["step": "查找 Café", "status": "completed"]], note: "")
    precondition(chat.turnPlan?.copyText.utf8.elementsEqual("1. [已完成] 查找 Café".utf8) == true)
    update([JSON]())
    precondition(chat.turnPlan == nil && chat.commandOutput.value == before + 3)
    precondition(chat.revision == revision && chat.lines.isEmpty && chat.draft == "稍后继续")
    chat.event("item/started", ["threadId": "parent", "turnId": "t",
      "item": ["type": "plan", "id": "text", "text": "计划正文"]], nil)
    update([live])
    precondition(chat.lines.count == 1 && chat.lines[0].text == "计划正文" && chat.turnPlan?.completed == 0)
    chat.event("turn/completed", ["threadId": "parent", "turn": ["id": "t", "status": "completed"]], nil)
    update([next])
    precondition(chat.turnPlan == nil && chat.lines.count == 1 && chat.draft == "稍后继续")
    print("PASS live plan replacement, exact copy, independent item text and stale or malformed updates")
  }

  @MainActor private static func checkWebSearch() throws {
    func web(_ id: String, _ query: String, _ action: JSON) -> JSON {
      ["type": "webSearch", "id": id, "query": query, "action": action]
    }
    let terms = ["alpha", "β 接口", "Cafe\u{301} 结果"]
    let search = web("s", "alpha ...", ["type": "search", "query": NSNull(), "queries": terms])
    let url = "https://docs.example.invalid/" + String(repeating: "a", count: 75) + "?lang=zh#末尾"
    let open = web("o", "", ["type": "openPage", "url": url])
    let find = web("f", "", ["type": "findInPage", "url": url, "pattern": "关键字"])
    let items = [search, open, find]
    let page = HistoryPage([["id": "t", "status": "completed", "items": items]])
    let rows = page.lines
    precondition(rows.count == 3 && rows[0].text.utf8.elementsEqual(terms.joined(separator: "\n").utf8))
    precondition(rows[0].activityTitle.contains("alpha") && rows[0].activityTitle.contains("3 条查询"))
    precondition(rows[1].activityTitle.hasPrefix("打开网页") && rows[1].text == url)
    precondition(rows[2].activityTitle.contains("关键字") && rows[2].text == "关键字\n" + url)
    let summary = ActivityDigest(rows, running: false)
    precondition(summary.title == "网页搜索 1 次（3 条查询），打开网页 1 次，页内查找 1 次")
    for (term, ids) in [("Café", ["t/s"]), ("末尾", ["t/f", "t/o"]), ("页内查找", ["t/f"])] {
      let filter = ActivityFilter.Request(query: term, records: rows)
      let matches = try filter.scan(after: nil)
      precondition(filter.visible(matches).map(\.id) == ids)
    }
    let chat = Chat(.codex, nil, "/tmp")
    defer { chat.close() }
    chat.running = true
    chat.sessionID = "parent"
    func emit(_ item: JSON, started: Bool = false) {
      chat.event(started ? "item/started" : "item/completed",
        ["threadId": "parent", "turnId": "t", "item": item], nil)
    }
    emit(["type": "webSearch", "id": "s", "query": "", "action": NSNull()], started: true)
    let running = ActivityDigest(chat.lines, running: true)
    precondition(running.live != nil && running.title.isEmpty)
    for item in items { emit(item) }
    emit(find)
    precondition(rows.elementsEqual(chat.lines) { $0.sameContent(as: $1) })
    func detail(_ query: String, _ action: JSON) -> String {
      Chat.line(web("x", query, action), turn: "t")!.text
    }
    precondition(detail("old", [:]) == "old" && detail("other", ["type": "other"]) == "other")
    precondition(detail("short", ["type": "search", "query": "full"]) == "full")
    precondition(detail("a", ["type": "search", "query": "a", "queries": ["a", "b"]]) == "a\nb")
    precondition(detail("all", ["type": "search", "query": "all", "queries": ["a", "b"]]) == "all\na\nb")
    precondition(detail("old", ["type": "findInPage", "url": NSNull()]) == "old")
    print("PASS web actions, complete query lists, searchable URLs and live replay")
  }

  @MainActor private static func checkReview() throws {
    let detail = "[P1] Cafe\u{301}.swift:7\r\n  缺少边界检查"
    let enter: JSON = ["type": "enteredReviewMode", "id": "in", "review": "未提交的更改"]
    let exit: JSON = ["type": "exitedReviewMode", "id": "out", "review": detail]
    let rows = HistoryPage([["id": "t", "status": "completed", "items": [enter, exit]]]).lines
    precondition(rows.map(\.activityTitle) == ["开始代码审查", "结束代码审查"])
    precondition(rows.allSatisfy { $0.kind == .tool && $0.activityKind == .review
      && $0.activity?.state == .unspecified && $0.label == $0.activityTitle })
    precondition(rows[0].text == "未提交的更改" && rows[1].text.utf8.elementsEqual(detail.utf8))
    precondition(Chat.line(enter, turn: "t", started: true)!.sameContent(as: rows[0]))
    precondition(Chat.line(exit, turn: "t", completed: true)!.sameContent(as: rows[1]))
    let summary = ActivityDigest(rows, running: true)
    precondition(summary.title == "开始代码审查，结束代码审查" && summary.live == nil)
    precondition(summary.icon == "doc.text.magnifyingglass" && rows.allSatisfy { $0.activityIcon == summary.icon })
    precondition(summary.failures == 0 && summary.declined == 0 && summary.unresolved == 0)
    precondition(ActivityDigest([rows[1]], running: false).title == "结束代码审查")
    for (term, ids) in [("代码审查", ["t/out", "t/in"]), ("未提交", ["t/in"]), ("Café.swift", ["t/out"])] {
      let search = ActivityFilter.Request(query: term, records: rows)
      let hits = try search.scan(after: nil)
      precondition(search.visible(hits).map(\.id) == ids)
    }
    print("PASS review boundaries, searchable details and neutral status on exit")
  }

  private static func checkCommandSummary() {
    let items: [JSON] = [
      ["type": "commandExecution", "id": "a", "command": "git status", "status": "completed"],
      ["type": "commandExecution", "id": "b", "command": "git diff", "status": "completed"],
      ["type": "commandExecution", "id": "c", "command": "rg private-query", "status": "completed",
        "commandActions": [["type": "search", "query": "private-query"]], "exitCode": 2,
        "aggregatedOutput": "search error"],
      ["type": "commandExecution", "id": "d", "command": "swift test", "status": "failed"],
    ]
    let rows = HistoryPage([["id": "t", "status": "completed", "items": items]]).lines
    let mixed = ActivityDigest(Array(rows.prefix(3)), running: true)
    precondition(mixed.title == "执行了 2 条命令" && mixed.failures == 1 && mixed.failureLabel == nil)
    precondition(rows[2].activity?.state == .failed && rows[2].activity?.exitCode == 2)
    precondition(rows[2].text == "rg private-query\nsearch error")
    for failed in [[rows[2]], [rows[2], rows[3]]] {
      let summary = ActivityDigest(failed, running: false)
      precondition(summary.title == "命令记录" && summary.live == nil && summary.failureLabel == nil)
      precondition(summary.failures == failed.count)
    }
    print("PASS quiet shell summaries, completed counts and preserved failure details")
  }

  @MainActor private static func checkExternalTools() throws {
    let hidden = "VEVTVF9QQVlMT0FE"
    let first = "Cafe\u{301}\r\n  保留缩进"
    let content: [JSON] = [
      ["type": "text", "text": first, "_meta": ["text": hidden]],
      ["type": "text", "text": hidden, "annotations": ["audience": ["assistant"]]],
      ["type": "text", "text": hidden, "annotations": ["audience": "user"]],
      ["type": "text", "text": hidden, "annotations": ["audience": ["user", "unknown"]]],
      ["type": "image", "data": hidden, "mimeType": "image/png"],
      ["type": "resource", "resource": ["uri": "fixture://image", "blob": hidden]],
      ["type": "text", "text": "可见结果", "annotations": ["audience": ["assistant", "user"]]],
    ]
    let result: JSON = ["content": content, "_meta": ["text": hidden], "structuredContent": ["text": hidden]]
    let mcp: JSON = ["type": "mcpToolCall", "id": "ok", "server": "library", "tool": "resolve",
      "arguments": ["input": hidden], "status": "completed", "result": result]
    // A tool failure can carry an MCP result instead of a transport error.
    let failed: JSON = ["type": "mcpToolCall", "id": "fail", "server": "library", "tool": "save",
      "arguments": [:], "status": "failed", "result": ["content": [["type": "text", "text": "保存失败"]]]]
    let offline: JSON = ["type": "mcpToolCall", "id": "offline", "server": "remote", "tool": "fetch",
      "arguments": [:], "status": "failed", "result": NSNull(), "error": ["message": "连接断开"]]
    let dynamic: JSON = ["type": "dynamicToolCall", "id": "dyn", "namespace": "notes", "tool": "collect",
      "arguments": ["text": hidden], "status": "completed", "success": true, "contentItems": [
        ["type": "inputText", "text": "首段"], ["type": "inputImage", "imageUrl": "data:image/png;base64," + hidden],
        ["type": "inputAudio", "audioUrl": "data:audio/wav;base64," + hidden], ["type": "inputText", "text": "末段"],
      ]]
    let items = [mcp, failed, offline, dynamic]
    let rows = HistoryPage([["id": "t", "status": "completed", "items": items]]).lines
    precondition(rows.count == 4 && rows.allSatisfy { $0.kind == .tool && $0.photos.isEmpty })
    precondition(rows[0].label == "MCP 工具" && rows[0].activity?.title == "library · resolve")
    precondition(rows[0].text.utf8.elementsEqual("library · resolve · completed\n\(first)\n可见结果".utf8))
    precondition(rows[1].activity?.state == .failed && rows[1].text.contains("保存失败"))
    precondition(rows[2].activity?.state == .failed && rows[2].text.contains("连接断开"))
    precondition(rows[3].label == "动态工具" && rows[3].activity?.title == "notes · collect")
    precondition(rows[3].text == "notes · collect · completed\n首段\n末段")
    let summary = ActivityDigest(rows, running: false)
    precondition(summary.failures == 2 && summary.failureLabel == "2 次失败")
    var rejected = dynamic
    rejected["namespace"] = NSNull()
    rejected["success"] = false
    let rejection = Chat.line(rejected, turn: "t")!
    precondition(rejection.activity?.state == .failed && rejection.activity?.title == "collect")
    for (term, ids) in [("library", ["t/fail", "t/ok"]), ("可见结果", ["t/ok"]), ("保存失败", ["t/fail"]),
      ("连接断开", ["t/offline"]), ("动态工具", ["t/dyn"]), ("notes", ["t/dyn"]), ("末段", ["t/dyn"]), (hidden, [])] {
      let request = ActivityFilter.Request(query: term, records: rows)
      let hits = try request.scan(after: nil)
      precondition(request.visible(hits).map(\.id) == ids)
    }
    let chat = Chat(.codex, nil, "/tmp")
    defer { chat.close() }
    chat.sessionID = "parent"
    chat.running = true
    for item in items {
      chat.event("item/completed", ["threadId": "parent", "turnId": "t", "item": item], nil)
    }
    precondition(rows.elementsEqual(chat.lines) { $0.sameContent(as: $1) })
    print("PASS MCP and dynamic tool results, failure details, audience filtering and searchable live replay")
  }

  @MainActor private static func checkMCPProgress() throws {
    let chat = Chat(.codex, nil, "/tmp")
    defer { chat.close() }
    chat.sessionID = "parent"
    chat.running = true
    func progress(_ message: Any, item: String = "m", thread: String = "parent", turn: String = "t") {
      chat.event("item/mcpToolCall/progress",
        ["threadId": thread, "turnId": turn, "itemId": item, "message": message], nil)
    }
    func emit(_ item: JSON, completed: Bool = false) {
      chat.event(completed ? "item/completed" : "item/started",
        ["threadId": "parent", "turnId": "t", "item": item], nil)
    }
    progress("不能认领下一轮")
    precondition(chat.activeTurn.isEmpty && chat.lines.isEmpty)
    chat.event("turn/started", ["threadId": "parent", "turn": ["id": "t"]], nil)
    progress("尚未开始")
    precondition(chat.lines.isEmpty)
    var mcp: JSON = ["type": "mcpToolCall", "id": "m", "server": "library", "tool": "read",
      "status": "inProgress", "arguments": [:]]
    emit(mcp)
    emit(["type": "dynamicToolCall", "id": "d", "tool": "read", "status": "inProgress", "arguments": [:]])
    precondition(chat.lines.count == 2 && chat.lines[0].text.isEmpty)
    progress("第一阶段")
    let request = ActivityFilter.Request(query: "第一阶段", records: chat.lines)
    let hits = try request.scan(after: nil)
    precondition(request.visible(hits).map(\.id) == ["t/m"])
    let byName = ActivityFilter.Request(query: "library", records: chat.lines)
    let named = try byName.scan(after: nil)
    precondition(byName.visible(named).map(\.id) == ["t/m"])
    progress("第二阶段 Café")
    progress("第二阶段 Cafe\u{301}")
    let latest = chat.lines
    precondition(latest.count == 2 && latest[0].activity?.state == .active)
    precondition(latest[0].text.utf8.elementsEqual("第二阶段 Cafe\u{301}".utf8))
    precondition(latest[0].activityTitle.contains("第二阶段"))
    precondition(ActivityFilter.Request(query: request.query, records: latest).visible(hits).isEmpty)
    // The old progress hit disappeared, but the service still matches.
    let visible = ActivityFilter.Request(query: byName.query, records: latest).visible(named)
    precondition(visible.count == 1 && visible[0].sameContent(as: latest[0]))
    emit(mcp)
    precondition(latest.elementsEqual(chat.lines) { $0.sameContent(as: $1) })
    let revision = chat.revision, commands = chat.commandOutput.value
    progress("第二阶段 Cafe\u{301}")
    progress("错误线程", thread: "other")
    progress("错误轮次", turn: "old")
    progress("空轮次", turn: "")
    progress("非 MCP", item: "d")
    progress("未知调用", item: "missing")
    progress(NSNull())
    chat.event("item/mcpToolCall/progress", ["threadId": "parent", "turnId": "t", "itemId": "m"], nil)
    precondition(chat.revision == revision && chat.commandOutput.value == commands)
    precondition(latest.elementsEqual(chat.lines) { $0.sameContent(as: $1) })
    progress("")
    precondition(chat.lines[0].text.isEmpty)
    progress("收尾")
    mcp["status"] = "completed"
    mcp["result"] = ["content": [["type": "text", "text": "最终内容"]]]
    emit(mcp, completed: true)
    progress("结束后的进度")
    let final = Chat.line(mcp, turn: "t")!
    precondition(chat.lines.count == 2 && chat.lines[0].sameContent(as: final) && final.text.contains("最终内容"))
    chat.event("turn/completed", ["threadId": "parent", "turn": ["id": "t", "status": "completed"]], nil)
    progress("迟到的进度")
    precondition(chat.lines.count == 2 && chat.lines[0].sameContent(as: final))
    print("PASS MCP progress replaces one active call and ignores premature, unrelated and late notifications")
  }

  @MainActor private static func checkFileChanges() {
    func change(_ kind: String, _ path: String, _ diff: String) -> JSON {
      ["kind": ["type": kind], "path": path, "diff": diff]
    }
    func patch(_ changes: [JSON], status: String = "completed") -> JSON {
      ["type": "fileChange", "id": "patch", "changes": changes, "status": status]
    }
    func counts(_ change: JSON) -> (Int, Int) {
      let item = ToolActivity.codex(patch([change]), started: false)
      return (item.additions, item.deletions)
    }
    // A Markdown file can itself contain an entire, valid unified diff.
    let example = "# Patch\n\n" + "```diff\n--- a\n+++ b\n@@ -1 +1 @@\n-before\n+after\n```\n"
    let add = change("add", "example.md", example.replacingOccurrences(of: "\n", with: "\r\n"))
    let remove = change("delete", "removed.txt", "@@ heading\n- bullet\n+ bullet\n\nlast")
    precondition(counts(add) == (9, 0) && counts(remove) == (0, 5))
    precondition(counts(change("delete", "patch.md", example)) == (0, 9))
    for (body, expected) in [("", 0), ("\n", 1), ("a\n\n", 2), ("a\u{2028}b\rc", 1)] {
      precondition(counts(change("add", "raw", body)) == (expected, 0))
    }
    // Inside a hunk, +++ and --- can be changed lines. A leading
    // combining mark in the source must not swallow the diff's sign.
    let diff = "--- a\n+++ b\n@@ -1,2 +1,3 @@\n old\n-old\n+new\n+++ example\n"
      + "@@ -9,2 +10,2 @@\n--- example\n+\u{301}\n end\n\n\nMoved to: new.md"
    var update = change("update", "changed.md", diff)
    update["kind"] = ["type": "update", "move_path": "new.md"]
    precondition(counts(update) == (3, 2))
    let changes = [update, add, remove]
    let history = HistoryPage([["id": "t", "status": "completed", "items": [patch(changes)]]])
    let summary = ActivityDigest(history.lines, running: false)
    precondition(summary.additions == 12 && summary.deletions == 7)
    let failed = Chat.line(patch(changes, status: "failed"), turn: "t")!
    precondition(ActivityDigest([failed], running: false).failureLabel == "1 次失败")
    for status in ["failed", "declined", "inProgress"] {
      let skipped = ToolActivity.codex(patch(changes, status: status), started: status == "inProgress")
      precondition(skipped.additions == 0 && skipped.deletions == 0)
    }
    print("PASS literal files containing patches, multi-hunk edits, line endings and completed totals")
  }

  private static func checkReplyChanges() throws {
    let turn = "轮-é", other = "轮-e\u{301}"
    func change(_ path: String, _ kind: String, _ body: String) -> JSON {
      ["path": path, "kind": ["type": kind], "diff": body]
    }
    func edit(_ id: String, _ changes: [JSON], _ status: String = "completed", in key: String? = nil) -> Line {
      Chat.line(["type": "fileChange", "id": id, "changes": changes, "status": status], turn: key ?? turn)!
    }
    let a = "é.md", b = "e\u{301}.md"
    // Embedded paths and diff syntax are literal content when adding a file.
    let raw = b + "\n@@ -1 +1 @@\n-old\r\n+new\r\n"
    let delta = "@@ -1 +1 @@\r\n--- content\r\n+\u{301}\r\n"
    #if !LEGACY_ACTIVITY_METADATA
      for move in ["move_path", "movePath"] {
        let row = edit("moved", [["path": "old.swift", "kind": ["type": "update", move: "new.swift"], "diff": delta]])
        let index = try ReplyChanges.collect([row][...], turn: turn, patch: nil)!.index()
        let block = try index.history(for: 0)
        let original = try DiffLines(row.text, review: .history(row))
        precondition(block.copyText == row.text && block.blocks.first?.title == "new.swift")
        for diff in [original, block.blocks[0].lines] {
          let targets = diff.indices.compactMap { diff.reviewTarget(at: $0) }
          precondition(targets.map(\.path) == ["old.swift", "new.swift"])
        }
      }
    #endif
    let first = edit("one", [change(a, "add", raw), change(b, "update", delta)])
    let later = edit("two", [change(a, "delete", "-raw\n+raw")])
    let noise = ["inProgress", "failed", "declined", "unknown"].map {
      edit($0, [change("ignored", "add", raw)], $0)
    } + [edit("other", [change("other", "add", raw)], in: other),
      Chat.line(["id": "cmd", "type": "commandExecution", "command": "git diff",
        "aggregatedOutput": first.text], turn: turn)!]
    let lines = noise + [first, later]
    precondition(ReplyChanges.collect(noise[...], turn: turn, patch: nil) == nil)
    precondition(ReplyChanges.collect(lines[...], turn: "", patch: nil) == nil)
    let changes = ReplyChanges.collect(lines[...], turn: turn, patch: "legacy\n+raw")!
    precondition(changes == ReplyChanges.collect(lines.suffix(2), turn: turn, patch: nil))
    let index = try changes.index()
    precondition(index.patch == nil && index.files.count == 2 && index.added == 5 && index.removed == 3)
    precondition(index.files.map(\.added) == [4, 1] && index.files.map(\.removed) == [2, 1])
    let all = try index.history(for: -1), one = try index.history(for: 0), two = try index.history(for: 1)
    precondition(SourceText.identical(all.copyText, first.text + "\n" + later.text))
    precondition(one.blocks.map(\.kind) == ["add", "delete"])
    precondition(SourceText.identical(one.copyText, a + "\n" + raw + "\n" + later.text))
    precondition(SourceText.identical(two.copyText, b + "\n" + delta))
    let literal = all.blocks[0].lines
    precondition(literal.reviewTarget(at: 2)?.line == 3 && literal.reviewTarget(at: 2)?.excerpt == "+-old")
    precondition(literal.reviewTarget(at: 4) == nil)
    precondition(all.blocks[2].lines.reviewTarget(at: 1) == one.blocks[1].lines.reviewTarget(at: 1))
    precondition(one.blocks[1].lines.reviewTarget(at: 1)?.isDeletion == true)
    let rawEdits = try DiffLines(first.text, review: .history(first))
    let targets = rawEdits.indices.compactMap { rawEdits.reviewTarget(at: $0) }
    precondition(targets.count == 6 && targets[0].path.utf8.elementsEqual(a.utf8))
    precondition(targets[4].path.utf8.elementsEqual(b.utf8) && targets[4].excerpt == "--- content")
    precondition(targets[5].line == 1 && targets[5].excerpt.utf8.elementsEqual("+\u{301}".utf8))
    let rejected = try DiffLines(noise[1].text, review: .history(noise[1]))
    precondition(rejected.indices.allSatisfy { rejected.reviewTarget(at: $0) == nil })
    print("PASS historical annotations respect file-edit byte boundaries, literal diffs and stable filtered anchors")

    let patch = "diff --git a/new b/new\n--- /dev/null\n+++ b/new\n@@ -0,0 +1 @@\n+live\n"
    let live = try ReplyChanges.collect(lines[...], turn: turn, patch: patch)!.index()
    precondition(live.files.map(\.path) == ["new"] && live.added == 1 && live.removed == 0)
    precondition(live.patch?.text(for: 0) == patch)
    var erased = edit("one", [])
    erased.text = first.text // A correction can retain obsolete text.
    precondition(!ReplyChanges.eligible(erased))
    precondition(!ReplyChanges.eligible(edit("missing", [["path": a], change(b, "update", " \n")])))
    precondition(ReplyChanges.eligible(edit("empty", [change(a, "add", "")])))
    let correction = edit("one", [change(a, "add", raw + "!"), change(b, "update", delta)])
    precondition(changes != ReplyChanges.collect([correction, later][...], turn: turn, patch: nil))
    print("PASS reply changes isolate turns, preserve raw files, replay edits in order and prefer the live patch")
  }

  @MainActor private static func checkFileHistory() async throws {
    let chat = Chat(.codex, nil, "/tmp")
    let reopened = Chat(.codex, nil, "/tmp")
    defer { chat.close(); reopened.close() }
    chat.sessionID = "history"
    reopened.sessionID = chat.sessionID
    func prompt(_ id: String, _ text: String) -> JSON {
      ["type": "userMessage", "id": id, "content": [["type": "text", "text": text]]]
    }
    func edit(_ id: String, _ changes: [JSON], _ status: String = "completed") -> JSON {
      ["type": "fileChange", "id": id, "changes": changes, "status": status]
    }
    func groups(_ source: Chat, query: String = "") throws -> [FileChangeHistory.Turn] {
      try FileChangeHistory(source.lines).matching(query)
    }
    let raw = "@@ -1 +1 @@\r\n-old\r\n+Cafe\u{301}\r\n"
    let a: JSON = ["path": "a.swift", "diff": raw, "kind": ["type": "update"]]
    let b: JSON = ["path": "b.md", "diff": "a.swift\n+example", "kind": ["type": "add"]]
    let shell: JSON = ["type": "commandExecution", "id": "sh", "command": "git diff",
      "aggregatedOutput": "文件变更 · completed\n+stdout"]
    let first = [prompt("q", "修复\n显示"), edit("one", [a, b]), shell, prompt("steer", "继续"),
      edit("two", [a], "failed")]
    let second = [prompt("q", "重试"), edit("one", [a]), edit("denied", [b], "declined")]
    let page = HistoryPage([["id": "a", "status": "completed", "items": first],
      ["id": "b", "status": "completed", "items": second]])
    chat.running = true
    chat.event("turn/started", ["threadId": "history", "turn": ["id": "a"]], nil)
    chat.event("turn/diff/updated", ["threadId": "history", "turnId": "a", "diff": "raw patch"], nil)
    for item in first {
      chat.event("item/completed", ["threadId": "history", "turnId": "a", "item": item], nil)
    }
    chat.event("turn/completed", ["threadId": "history", "turn": ["id": "a", "status": "completed"]], nil)
    precondition(chat.turnDiff.text == "raw patch")
    chat.running = true
    let previous = try groups(chat)
    precondition(chat.turnDiff.text.isEmpty && previous.map(\.prompt) == ["修复 显示"])
    precondition(previous[0].events.map(\.row.id) == ["a/one", "a/two"])
    let expected = "a.swift\n" + raw + "\nb.md\na.swift\n+example"
    precondition(previous[0].events[0].row.text.utf8.elementsEqual(expected.utf8))
    precondition(previous[0].events[1].row.activity?.state == .failed)
    precondition(reopened.accept(page) && reopened.turnDiff.text.isEmpty)
    let history = try groups(reopened)
    precondition(history.map(\.id) == ["b", "a"] && history[0].events[1].row.activity?.state == .declined)
    precondition(Set(history.flatMap(\.events).map(\.id)).count == 4)
    precondition(history[1].events.elementsEqual(previous[0].events) { $0.row.sameContent(as: $1.row) })
    let filtered = try groups(reopened, query: "example")
    precondition(filtered.map(\.prompt) == ["重试", "修复 显示"])
    precondition(filtered.flatMap(\.events).map(\.row.id) == ["b/denied", "a/one"])
    let missing = [edit("one", []), edit("two", [["path": "a.swift"], ["path": "b.md"]])]
    reopened.accept(HistoryPage([["id": "b", "status": "completed", "items": missing]]))
    let corrected = try groups(reopened)
    precondition(corrected[0].events.count == 2 && corrected[0].events.allSatisfy(\.row.text.isEmpty))
    reopened.prepend(HistoryPage([["id": "z", "status": "completed", "items": [edit("one", [b])]]]))
    let earlier = try groups(reopened)
    precondition(earlier.map(\.id) == ["b", "a", "z"] && earlier[2].prompt.isEmpty)
    precondition(earlier[0].events[0].id == history[0].events[0].id)
    precondition(filtered[0].events[0].id == history[0].events[1].id)
    let pathsOnly = try groups(reopened, query: "b.MD")
    precondition(pathsOnly.flatMap(\.events).map(\.row.id) == ["b/two", "a/one", "z/one"])
    let ignored = try FileChangeHistory([Chat.line(shell, turn: "none")!])
    precondition(ignored.turns.isEmpty)

    let ambiguous = Chat.line(edit("", [b]), turn: "dupe")!
    let duplicateRow = Chat.line(edit("one", [b]), turn: "dupe")!
    let duplicate = try FileChangeHistory([ambiguous, duplicateRow, duplicateRow])
    let replacement = try FileChangeHistory([ambiguous, duplicateRow, duplicateRow])
    let duplicateIDs = duplicate.turns[0].events.map(\.id)
    precondition(Set(duplicateIDs).count == 3)
    precondition(Set(duplicateIDs).isDisjoint(with: replacement.turns[0].events.map(\.id)))

    reopened.running = true
    reopened.event("turn/started", ["threadId": "history", "turn": ["id": "live"]], nil)
    reopened.event("item/started", ["threadId": "history", "turnId": "live", "item": shell], nil)
    reopened.upsert(Line(id: "live/current", kind: .agent, text: "回复"))
    reopened.upsert(Line(id: "live/current", kind: .agent, text: "回复续写"))
    let revision = reopened.earlierOutput.base
    reopened.event("item/commandExecution/outputDelta",
      ["threadId": "history", "turnId": "live", "itemId": "sh", "delta": "输出"], nil)
    reopened.event("item/agentMessage/delta",
      ["threadId": "history", "turnId": "live", "itemId": "current", "delta": "仍在写"], nil)
    reopened.flushText()
    precondition(reopened.lines.last?.text.hasSuffix("仍在写") == true)
    precondition(reopened.lines[reopened.lines.count - 2].text.hasSuffix("输出"))
    precondition(reopened.earlierOutput.base == revision)
    reopened.upsert(Chat.line(edit("one", [b]), turn: "b")!)
    precondition(reopened.earlierOutput.base != revision)

    let largeBody = String(repeating: "+some unchanged content\n", count: 80_000) + "+last unique change"
    let largeChange: JSON = ["path": "large.txt", "diff": largeBody, "kind": ["type": "add"]]
    let entries = (0..<20_000).map { Line(id: "\($0)/answer", kind: .agent, text: "答复") }
    let fixture = entries + [Chat.line(edit("large", [largeChange]), turn: "large")!]
    let indexed = try await readProject { try FileChangeHistory(fixture) }
    let exact = try await readProject { try indexed.matching("LAST UNIQUE CHANGE") }
    precondition(exact.flatMap(\.events).first?.row.text.utf8.elementsEqual(("large.txt\n" + largeBody).utf8) == true)
    let cancelled = Task.detached {
      withUnsafeCurrentTask { $0?.cancel() }
      return try indexed.matching("last unique change")
    }
    do {
      _ = try await cancelled.value
      preconditionFailure("cancelled history search returned a result")
    } catch is CancellationError {}
    print("PASS file history, exact large patch, corrections, stable filtering and paging, cancellation and stream isolation")
  }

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
    chat.event("item/tool/requestUserInput", ["threadId": "parent", "turnId": "t", "isBlocking": false,
      "questions": [["id": "extra", "question": "有其他要求吗？"]]], "optional")
    checkPhase(.question, badge: true)
    chat.event("serverRequest/resolved", ["threadId": "parent", "requestId": "optional"], nil)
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
    checkTurnDiff()
    checkPlans()
    try checkWebSearch()
    try checkReview()
    checkCommandSummary()
    try checkExternalTools()
    try checkMCPProgress()
    checkFileChanges()
    try checkReplyChanges()
    try await checkFileHistory()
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
