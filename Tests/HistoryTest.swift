import Foundation
#if canImport(AppKit)
import AppKit
import Combine
#else
import Glibc
#endif

@main struct HistoryTest {
  // Exercise the real history join and live transcript without retaining a
  // second copy of the fixture. Page zero is the newest 16-turn older page.
  @MainActor static func checkHistoryWindow(stress: Bool) {
    let pages = stress ? 3_125 : 16
    let newest = pages * 16
    func cursor(_ n: Int) -> String { n == pages ? "" : "opaque-\(n)" }
    func page(_ n: Int) -> HistoryPage {
      let start = newest - (n + 1) * 16
      var result = HistoryPage((start..<(start + (n < 0 ? 8 : 16))).map { t -> JSON in
        let q: JSON = ["type": "userMessage", "id": "q", "content": [["type": "text", "text": "问 \(t)"]]]
        let a: JSON = ["type": "agentMessage", "id": "a", "text": "答 \(t)"]
        return ["id": "t\(t)", "status": "completed", "items": [q, a]]
      })
      result.next = cursor(n + 1)
      return result
    }
    let chat = Chat(.codex, nil, "/tmp")
    defer { chat.close() }
    chat.sessionID = "window"
    chat.historyReady = true
    precondition(chat.accept(page(-1)) && chat.lines.count == 16)
    let recent = chat.lines.map(\.id)
    chat.running = true
    chat.activeTurn = "live"
    var live = ""
    func append(_ delta: String) {
      chat.event("item/agentMessage/delta", ["threadId": chat.sessionID, "turnId": "live",
        "itemId": "reply", "delta": delta], nil)
      chat.flushText()
      live += delta
      precondition(chat.lines.last?.id == "live/reply" && chat.lines.last?.text == live)
    }
    append("开始")
    func verify(_ n: Int) {
      let rows = min(n, 10) * 32
      precondition(chat.lines.count == rows + 17 && chat.historyWindow.count == rows)
      precondition(chat.historyWindow.gapPages == max(0, n - 10))
      precondition(chat.historyWindow.gap == (n > 10 ? recent[0] : nil))
      precondition(chat.earlier == cursor(n))
      precondition(chat.historyCursor == cursor(n > 10 ? n - 11 : n))
      let first = newest - n * 16
      for i in 0..<rows {
        let role = i.isMultiple(of: 2) ? "q" : "a"
        precondition(chat.lines[i].id == "t\(first + i / 2)/\(role)")
      }
      precondition(chat.lines[rows..<(rows + 16)].map(\.id) == recent)
      precondition(chat.lines.last?.text == live && chat.activeTurn == "live" && chat.running)
    }
    for n in 0..<pages {
      precondition(chat.earlier == cursor(n))
      chat.prepend(page(n))
      chat.trimHistory(older: true)
      verify(n + 1)
    }
    append("，继续")
    let next = pages - 11
    let saved = page(next)
    let stamp = chat.revision
    func reject(_ bad: HistoryPage, _ token: String) {
      precondition(!chat.restoreHistoryPage(bad, cursor: token, trimming: true))
      precondition(chat.revision == stamp)
      verify(pages)
    }
    reject(saved, cursor(next + 1))
    var bad = saved
    bad.turnIDs.swapAt(3, 4)
    reject(bad, cursor(next))
    bad = saved
    bad.lines[0].id = "changed/q"
    reject(bad, cursor(next))
    bad = saved
    bad.lines[3].id = chat.lines[1].id
    reject(bad, cursor(next))
    bad = saved
    bad.lines[3].id = "different/answer"
    reject(bad, cursor(next))
    bad = saved
    bad.results[bad.turnIDs[2]] = TurnResult.codex(["status": "inProgress"])
    reject(bad, cursor(next))
    for n in (0...next).reversed() {
      let before = chat.revision
      precondition(chat.restoreHistoryPage(page(n), cursor: cursor(n), trimming: true))
      precondition(chat.revision == before + 1)
      verify(n + 10)
    }
    append("，回来")
    // A jump bypasses the gap without fetching every skipped page, and
    // leaves the original cursor reusable for the very next upward scroll.
    for n in 10..<16 {
      chat.prepend(page(n))
      chat.trimHistory(older: true)
      verify(n + 1)
    }
    // A partial page cannot join the eviction window, but must not
    // strand the gap below it or disappear on the next restore.
    var partial = HistoryPage([])
    partial.lines = [Line(id: "partial/a", kind: .agent, text: "残页")]
    chat.prepend(partial)
    precondition(chat.restoreHistoryPage(page(5), cursor: cursor(5), trimming: true))
    precondition(chat.lines.first?.id == "partial/a" && chat.historyWindow.gapPages == 5)
    chat.returnToRecentHistory()
    verify(0)
    append("，结束")
    chat.prepend(page(0))
    verify(1)
    print("PASS history window", pages * 32, "paged rows, reverse restore, cursor integrity, jump and live tail")
  }

  @MainActor static func checkAsyncQuestions() {
    let chat = Chat(.codex, nil, "/tmp")
    defer { chat.close() }
    chat.running = true
    chat.sessionID = "fixture"
    chat.draft = "保留已有输入"
    let question = "测试范围\r\n包含哪些场景？"
    let text = question + "\n- 全部\n- 搜索"
    var item: JSON = ["type": "agentMessage", "id": "ask", "delivery": "async", "text": text]
    let ordinary = Chat.line(item, turn: "t")!
    precondition(ordinary.suggestions.isEmpty)
    item["questions"] = [
      ["title": question, "options": ["全部", "搜索"]],
      ["title": "还有其他要求吗？", "options": NSNull()],
      ["title": "测试语言", "options": [" ", "e\u{301}"]],
    ] as [JSON]
    func emit(_ method: String) {
      chat.event(method, ["threadId": "fixture", "turnId": "t", "item": item], nil)
    }
    emit("item/started")
    emit("item/completed")
    let row = chat.lines[0]
    precondition(chat.lines.count == 1 && row.kind == .agent && row.text == text)
    precondition(chat.requests.isEmpty && chat.draft == "保留已有输入")
    precondition(row.suggestions.map(\.answer) == ["全部", "搜索", "e\u{301}"])
    precondition(row.draftReply(row.suggestions[1], current: row) == "> 测试范围\n> 包含哪些场景？\n\n搜索")
    precondition(row.draftReply(row.suggestions[2], current: row)?.utf8.elementsEqual("> 测试语言\n\ne\u{301}".utf8) == true)
    let page = HistoryPage([["id": "t", "status": "inProgress", "items": [item]]])
    precondition(page.lines[0].sameContent(as: row))
    // Only metadata changed. An old open menu must not submit a withdrawn choice.
    item["questions"] = [["title": question, "options": ["全部"]]]
    let updated = HistoryPage([["id": "t", "status": "inProgress", "items": [item]]])
    precondition(chat.accept(updated) && chat.lines[0].suggestions.count == 1)
    precondition(row.draftReply(row.suggestions[1], current: chat.lines.first) == nil)
    item["delivery"] = nil
    precondition(Chat.line(item, turn: "t")!.sameContent(as: ordinary))
    print("PASS async questions, exact draft choices, ordinary Markdown and metadata-only corrections")
  }

  @MainActor static func checkReviewReplay() {
    // A reconnect can assign a stored item ID to a different event.
    // Blank review snapshots are authoritative, even after a full report.
    let chat = Chat(.codex, nil, "/tmp")
    defer { chat.close() }
    let prompt: JSON = ["id": "1", "type": "userMessage", "content": [
      ["type": "text", "text": "原始提问"], ["type": "image", "url": "data:image/png;base64,AQID"],
    ]]
    let generated: JSON = ["id": "2", "type": "imageGeneration", "status": "completed", "result": "BAUG"]
    let entry: JSON = ["id": "1", "type": "enteredReviewMode", "review": ""]
    let report: JSON = ["id": "2", "type": "exitedReviewMode", "review": "报告\n[P1] 路径检查"]
    func accept(_ items: [JSON]) {
      let page = HistoryPage([["id": "t", "status": "completed", "items": items]])
      precondition(chat.accept(page))
      precondition(chat.lines.elementsEqual(page.lines) { $0.sameContent(as: $1) })
    }
    accept([prompt, generated])
    precondition(chat.lines.allSatisfy { $0.photos.count == 1 })
    accept([entry, report])
    precondition(chat.lines[0].text.isEmpty && chat.lines[1].text == "报告\n[P1] 路径检查")
    precondition(chat.lines.allSatisfy { $0.photos.isEmpty && $0.activity?.kind == .review })
    let revision = chat.revision
    accept([entry, report])
    precondition(chat.revision == revision)
    var corrected = report
    corrected["review"] = ""
    accept([corrected, entry])
    precondition(chat.lines.allSatisfy { $0.text.isEmpty })
    accept([report, entry])
    accept([["type": "agentMessage", "id": "2", "text": ""], entry])
    precondition(chat.lines[0].kind == .agent && chat.lines[0].text.isEmpty)
    print("PASS review correction, renumbered messages and images stay with their owners")
  }

  @MainActor static func checkPreparedHistory() async {
    var page = HistoryPage([["id": "t", "status": "completed"]])
    page.lines = (0..<4096).map { Line(id: "t/\($0)", kind: .agent, text: "正文 \($0)") }
    let original = page.lines
    guard let replay = await page.preparing(original, unique: true, revision: 10) else {
      preconditionFailure("unexpected cancellation")
    }
    precondition(replay.revision == 10 && replay.tail == nil)
    page.lines[4095].text = "a\u{340}"
    guard let edit = await page.preparing(original, unique: true, revision: 11),
      let tail = edit.tail else { preconditionFailure("missing correction") }
    precondition(edit.revision == 11 && tail.start == 4095 && tail.lines.count == 1)
    precondition(tail.lines[0].text.utf8.elementsEqual("a\u{340}".utf8))
    precondition(original[4095].text == "正文 4095")
    page.lines[4094].id = "t/renumbered"
    guard let replacement = await page.preparing(original, unique: true, revision: 12),
      let full = replacement.tail else { preconditionFailure("missing renumber") }
    precondition(full.start == 0 && full.lines.count == 4096)
    precondition(full.lines[4094].id == "t/renumbered" && original[4094].id == "t/4094")
    print("PASS prepared no-op, correction, renumbering, original versions and source bytes")
  }

  @MainActor static func checkOrderedHistory() {
    let chat = Chat(.codex, nil, "/tmp")
    defer { chat.close() }
    func message(_ id: String, _ text: String) -> JSON {
      ["type": "agentMessage", "id": id, "text": text]
    }
    let header: JSON = ["id": "p", "status": "completed", "items": [message("x", "prefix")]]
    let question: JSON = [
      "type": "userMessage", "id": "q",
      "content": [["type": "image", "url": "data:image/png;base64,AQID"]],
    ]
    let reply: JSON = [
      "id": "t", "status": "completed", "items": [question, message("r", "a\u{340}")],
    ]
    let original = HistoryPage([header, reply])
    precondition(chat.accept(original) && chat.lines.count == 3)
    let stamp = chat.revision, held = chat.lines
    let photo = held[1].photos.first!.id
    var refresh = HistoryPage([reply])
    refresh.lines[1].text = "a\u{300}"
    refresh.durations["t"] = 65
    precondition(chat.accept(refresh) && chat.revision == stamp + 1)
    precondition(held[2].text.utf8.elementsEqual("a\u{340}".utf8))
    precondition(chat.lines[2].text.utf8.elementsEqual("a\u{300}".utf8))
    precondition(chat.lines[1].photos.first?.id == photo && chat.durations["t"] == 65)
    precondition(chat.accept(refresh) && chat.revision == stamp + 1)
    // A matching suffix does not prove the entire turn was contiguous.
    chat.lines.insert(Line(id: "t/early", kind: .agent, text: "retired"), at: 0)
    precondition(chat.accept(refresh) && chat.lines.map(\.id) == ["p/x", "t/q", "t/r"])
    // Duplicate IDs from both sides cannot go through an aligned zip.
    let duplicate = refresh.lines[1]
    chat.lines.append(duplicate)
    refresh.lines.append(duplicate)
    refresh.lines[2].text = "ignore"
    precondition(chat.accept(refresh) && chat.lines.count == 3)
    precondition(chat.lines[2].text.utf8.elementsEqual(duplicate.text.utf8))
    precondition(chat.lines[1].photos.first?.id == photo)
    print("PASS ordered history, canonical edit, held rows, image identity, interleaving and duplicate IDs")
  }

  @MainActor static func checkPromptPhotos() {
    let chat = Chat(.codex, nil, "/tmp")
    defer { chat.close() }
    let a = Attachment(data: Data([1])), b = Attachment(data: Data([2]))
    func user(_ id: String, _ photos: [Attachment] = [], text: String = "e\u{301}") -> Line {
      Line(id: "t/" + id, kind: .user, text: text, photos: photos)
    }
    func check(_ live: [Line], _ fresh: [Line], _ expected: [[Attachment]], status: String = "completed") {
      var page = HistoryPage([["id": "t", "status": status]])
      page.lines = fresh
      chat.lines = live
      precondition(chat.accept(page))
      precondition(chat.lines.map(\.id) == fresh.map(\.id))
      precondition(chat.lines.map(\.text).elementsEqual(fresh.map(\.text), by: SourceText.identical))
      precondition(chat.lines.map { $0.photos.map(\.id) } == expected.map { $0.map(\.id) })
      let stamp = chat.revision
      precondition(chat.accept(page) && chat.revision == stamp)
    }
    // The attachment ID changes on the wire, but the bytes identify the original photo.
    let wire = Attachment(data: a.data)
    // A corrected caption can arrive without changing the images.
    check([user("q", [a, b])], [user("q", [wire, b], text: "updated")], [[a, b]])
    check([user("q", [a, b])], [user("q", [b, wire])], [[b, wire]])
    let gap = Attachment(data: Data())
    let prior = [user("q", [a, b])]
    check(prior, [user("q", [wire, gap])], [[a, b]])
    check(prior, [user("q", [wire, gap], text: "é")], [[wire, gap]])
    check(prior, [user("other", [wire, gap])], [[wire, gap]])
    check(prior, [user("q", [b, gap])], [[b, gap]])
    check([user("q", [a, b, a])], [user("q", [wire, gap, b])], [[wire, gap, b]])
    check(prior, [user("q", [gap])], [[gap]])
    let blank = Attachment(data: Data())
    check(prior, [user("q", [gap, blank])], [[gap, blank]])
    for key in ["", "pending"] {
      check([user(key, [a, b])], [user(key, [wire, gap])], [[wire, gap]])
    }
    let duplicate = user("q", [a, a]), partial = user("q", [wire, gap])
    check(prior + [duplicate], [partial], [[wire, gap]])
    var repeated = HistoryPage([["id": "t", "status": "completed"]])
    repeated.lines = [partial, duplicate]
    chat.lines = prior
    precondition(chat.accept(repeated) && chat.lines.count == 1)
    precondition(chat.lines[0].photos.map(\.id) == [wire.id, gap.id])
    for prefix: [JSON] in [
      [wire.input(codex: true), ["type": "image", "url": "https://image.invalid"]],
      [["type": "image", "url": "data:image/png,AQ=="]],
    ] {
      let mixed = prefix + [gap.input(codex: true), ["type": "text", "text": prior[0].text]]
      let item: JSON = ["type": "userMessage", "id": "q", "content": mixed]
      let parsed = Chat.line(item, turn: "t")!
      check(prior, [parsed], [parsed.photos])
      precondition(parsed.photos.map(\.data) == [a.data])
    }
    let live = [user("z", [a]), user("q")]
    check(live, [user("q", [wire]), user("z")], [[wire], []])
    check(live, [user("z"), user("q", [wire])], [[], [wire]], status: "interrupted")
    check(live + [user("a", text: "other")], [user("q", [wire]), user("z")], [[wire], []])
    // A complete set of stable supplement IDs can resolve a synthetic alias.
    let pending = [user("pending", [a, b]), user("z"), user("a", text: "next")]
    check(pending, [user("q"), user("z"), user("a", text: "next")], [[a, b], [], []])
    check(pending, [user("q"), user("a", text: "next"), user("z")], [[a, b], [], []])
    check(pending, [user("q"), user("z"), user("new", text: "next")], [[], [], []])
    check(pending, [user("q"), user("z"), user("a", text: "changed")], [[], [], []])
    check(pending, [user("q", text: "é"), user("z"), user("a", text: "next")], [[], [], []])
    check([user("pending", [a])], [user("q")], [[]])
    // Never move photos merely because two text-only items changed order.
    check(live, [user("q"), user("z")], [[], [a]])
    check(live, [user("q", [b]), user("z")], [[b], [a]])
    check(live, [user("q", [wire], text: "é"), user("z")], [[wire], [a]])
    check(live, [user("q", [wire]), user("z")], [[wire], [a]], status: "inProgress")
    check([user("z", [a]), user("q", [a])], [user("q", [wire]), user("z")], [[a], [a]])
    // The reader's prepared image path still goes through the same
    // thread, turn, item and finalization checks as generic events.
    chat.lines = []
    chat.sessionID = "fixture"
    chat.running = true
    chat.activeTurn = "live"
    func echo(_ method: String, _ photos: [Attachment], thread: String = "fixture", turn: String = "live") {
      let content = photos.map { $0.input(codex: true) } + [["type": "text", "text": prior[0].text]]
      let item: JSON = ["type": "userMessage", "id": "q", "content": content]
      let params: JSON = ["threadId": thread, "turnId": turn, "item": item]
      chat.rpc.onUserMessage?(method, params, WireUserMessage(content))
    }
    echo("item/completed", [a], thread: "other")
    echo("item/completed", [b], turn: "old")
    precondition(chat.lines.isEmpty)
    echo("item/started", [a, b])
    precondition(chat.lines.count == 1 && chat.lines[0].photos.map(\.data) == [a.data, b.data])
    let ids = chat.lines[0].photos.map(\.id)
    echo("item/completed", [a, gap])
    echo("item/completed", [b])
    precondition(chat.lines[0].photos.map(\.id) == ids)
    precondition(SourceText.identical(chat.lines[0].text, prior[0].text))
    print("PASS confirmed question photos, matching supplements, synthetic IDs and stable history replay")
  }

  @MainActor static func checkInterruptedTools() {
    for type in ["mcpToolCall", "dynamicToolCall"] {
      for status in ["completed", "failed", "declined"] {
        let chat = Chat(.codex, nil, "/tmp")
        defer { chat.close() }
        chat.sessionID = "fixture"
        chat.running = true
        func apply(_ item: JSON, status: String) -> Bool {
          chat.accept(HistoryPage([["id": "t", "status": status, "items": [item]]]))
        }
        let active: JSON = ["type": type, "id": "call", "status": "inProgress",
          "server": "docs", "namespace": "docs", "tool": "read"]
        var result = active
        result["status"] = status
        if type == "mcpToolCall" {
          result["result"] = ["content": [["type": "text", "text": "confirmed"]]]
        } else {
          result["contentItems"] = [["type": "inputText", "text": "confirmed"]]
        }
        chat.event("item/completed", ["threadId": "fixture", "turnId": "t", "item": result], nil)
        let prior = chat.lines[0], revision = chat.revision
        precondition(prior.text.contains("confirmed"))
        chat.rpc.onLoss?("fixture")
        for turn in ["inProgress", "interrupted", "completed", "failed"] {
          precondition(apply(active, status: turn) && chat.lines[0].sameContent(as: prior))
          precondition(chat.revision == revision)
        }
        var corrected = active
        corrected["status"] = "completed"
        precondition(apply(corrected, status: "completed") && !chat.lines[0].text.contains("confirmed"))
        precondition(chat.lines[0].activity?.state == .done && chat.revision == revision + 1)
        var different = active
        different["tool"] = "write"
        precondition(apply(different, status: "interrupted") && chat.lines[0].activity?.state == .active)
      }
    }
    print("PASS stale active MCP and dynamic calls after loss, final corrections and changed tools")
  }

  // Synchronous, simulated transport loss. Close cancels automatic recovery
  // before yielding the main actor. Only synthetic pages enter this Chat.
  @MainActor static func checkInterruptedCommand() {
    for status in ["completed", "failed", ""] {
      for output: Any? in ["A\n", "", nil, NSNull()] {
        let chat = Chat(.codex, nil, "/tmp")
        defer { chat.close() }
        chat.sessionID = "fixture"
        chat.running = true
        var notices = [String]()
        chat.changed = { notices.append($0) }
        func event(_ method: String, _ parameters: JSON) {
          var params = parameters
          params["threadId"] = "fixture"
          params["turnId"] = "t"
          chat.rpc.onEvent?(method, params, nil)
        }
        func page(_ item: JSON) -> HistoryPage {
          HistoryPage([["id": "t", "status": "inProgress", "items": [item]]])
        }
        var command: JSON = [
          "type": "commandExecution", "id": "c", "command": "read", "status": "inProgress",
        ]
        event("item/started", ["item": command])
        event("item/commandExecution/outputDelta", ["itemId": "c", "delta": "A\nB\n"])
        command["status"] = status
        command["aggregatedOutput"] = output
        event("item/completed", ["item": command])
        let prior = chat.lines[0], revision = chat.revision, barrier = chat.toolBarrier
        let outputs = chat.commandOutput.value
        precondition(prior.text == "read\n" + ((output as? String) ?? "A\nB\n"))
        chat.draft = "next"
        chat.rpc.onLoss?("fixture")
        event("turn/completed", ["turn": ["id": "t", "status": "completed"]])
        precondition(chat.lastStatus == "unknown" && chat.draft == "next")
        command["status"] = "inProgress"
        command["aggregatedOutput"] = "A\nB\n"
        for _ in 0..<2 {
          precondition(chat.accept(page(command)) && chat.lines[0].sameContent(as: prior))
          precondition(chat.revision == revision && chat.toolBarrier == barrier)
          precondition(chat.commandOutput.value == outputs && notices == ["结果待确认"])
        }
        // The turn can be terminal while its last persisted command is
        // still marked in progress. Only the turn should finish here.
        for outcome in ["interrupted", "completed", "failed"] {
          let stale = HistoryPage([["id": "t", "status": outcome, "items": [command]]])
          precondition(stale.lines[0].activity?.state == .active && !stale.lines[0].commandOutput.finished)
          precondition(chat.accept(stale) && chat.lines[0].sameContent(as: prior))
          precondition(chat.accept(stale) && chat.revision == revision && chat.toolBarrier == barrier)
        }
        command["status"] = "completed"
        command["aggregatedOutput"] = "e\u{301}\n"
        precondition(chat.accept(page(command)) && chat.revision == revision + 1)
        precondition(chat.lines[0].text.utf8.elementsEqual("read\ne\u{301}\n".utf8))
        precondition(chat.accept(page(command)) && chat.revision == revision + 1)
        command["command"] = "read\nnext"
        command["status"] = "inProgress"
        command["aggregatedOutput"] = nil
        precondition(chat.accept(page(command)) && chat.lines[0].text == "read\nnext\n")
        precondition(chat.lines[0].activity?.state == .active)
      }
    }
    let live = Chat(.codex, nil, "/tmp")
    defer { live.close() }
    live.sessionID = "fixture"
    live.running = true
    func finish(_ command: String, _ output: Any?) {
      var item: JSON = [
        "type": "commandExecution", "id": "c", "command": command, "status": "completed",
      ]
      item["aggregatedOutput"] = output
      live.event("item/completed", ["threadId": "fixture", "turnId": "t", "item": item], nil)
    }
    finish("a\u{340}", NSNull())
    finish("a\u{340}", "A\nB\n")
    precondition(live.lines[0].text.hasSuffix("A\nB\n"))
    finish("a\u{340}", "A\n")
    let version = live.revision
    finish("a\u{340}", "A\n")
    finish("a\u{340}", nil)
    finish("a\u{300}", "wrong")
    precondition(live.lines[0].text.utf8.elementsEqual("a\u{340}\nA\n".utf8) && live.revision == version)
    finish("a\u{340}", "")
    precondition(live.lines[0].text.utf8.elementsEqual("a\u{340}\n".utf8))
    print("PASS interrupted commands, stale pages, explicit corrections and command identity")
  }

  // A resume can replay another turn before this prompt reaches turn/start.
  // Exercise the waiting state synchronously, before the submit task can run.
  @MainActor static func checkUnsentResume() {
    let chat = Chat(.codex, nil, "/tmp")
    defer { chat.close() }
    chat.sessionID = "fixture"
    chat.ready = true
    var notices = [String]()
    chat.changed = { notices.append($0) }
    let photo = Attachment(data: Data([1, 2, 3])), nextPhoto = Attachment(data: Data([4]))
    let original = "\t  first\r\n", next = "  next e\u{301}🙂\n"
    chat.draft = original
    chat.photos = [photo]
    chat.submit()
    chat.draft = next
    chat.photos = [nextPhoto]
    chat.rpc.onEvent?("item/commandExecution/requestApproval",
      ["threadId": "fixture", "turnId": "old", "command": "pwd"], 1)
    chat.rpc.onEvent?("item/agentMessage/delta",
      ["threadId": "fixture", "turnId": "old", "itemId": "r", "delta": "old"], nil)
    #if TANDEM_RUST
      chat.rpc.onDelta?(.init(method: "item/agentMessage/delta", threadID: "fixture",
        turnID: "old", itemID: "r", text: "old"))
    #endif
    chat.rpc.onEvent?("turn/completed",
      ["threadId": "fixture", "turn": ["id": "old", "status": "completed"]], nil)
    chat.rpc.onEvent?("thread/tokenUsage/updated",
      ["threadId": "fixture", "tokenUsage": ["last": ["totalTokens": 32]]], nil)
    precondition(chat.running && chat.activeTurn.isEmpty && chat.pendingUser?.text == "first")
    precondition(chat.lines.isEmpty && chat.requests.isEmpty && notices.isEmpty && chat.contextUsed == 32)
    chat.rpc.lost()
    precondition(chat.draft.utf8.elementsEqual((original + "\n" + next).utf8))
    precondition(chat.photos.map(\.id) == [photo.id, nextPhoto.id])
    precondition(!chat.running && chat.lastStatus.isEmpty && notices == ["消息未发送"])
    print("PASS stale turn ignored during resume, unsent draft and image restored on loss")
  }

  @MainActor static func checkImageImports() async throws {
    func wait(_ ready: () -> Bool) async throws {
      for _ in 0..<200 where !ready() { try await Task.sleep(for: .milliseconds(5)) }
      guard ready() else { throw Issue("Timed out waiting for image queue") }
    }
    let chat = Chat(.codex, nil, "/tmp"), other = Chat(.codex, nil, "/tmp")
    defer { chat.close(); other.close() }
    chat.ready = true
    chat.sessionID = "fixture"
    var gate: CheckedContinuation<Void, Never>?
    var order = [Int]()
    chat.enqueueImageImport {
      await withCheckedContinuation { gate = $0 }
      order.append(1)
    }
    precondition(chat.importingImages && chat.hasDraft && chat.workspaceDraft.text.isEmpty)
    chat.draft = "first"
    precondition(!chat.canSend)
    chat.running = true
    chat.activeTurn = "live"
    precondition(!chat.canSupplement)
    chat.enqueueImageImport { order.append(2) }
    other.enqueueImageImport { order.append(0) }
    try await wait { gate != nil && !other.importingImages }
    precondition(order == [0] && !other.hasDraft)
    chat.enqueueImageImport { order.append(3) }
    gate?.resume()
    try await wait { !chat.importingImages }
    precondition(order == [0, 1, 2, 3] && chat.canSupplement)
    chat.finish()

    // A cancelled decode can return after a new batch starts. It must
    // not consume the new batch's second job or release its send guard.
    var stale: CheckedContinuation<Void, Never>?, fresh: CheckedContinuation<Void, Never>?
    var returned = false
    chat.enqueueImageImport {
      await withCheckedContinuation { stale = $0 }
      precondition(Task.isCancelled)
      returned = true
    }
    chat.enqueueImageImport { preconditionFailure("cancelled paste ran") }
    try await wait { stale != nil }
    chat.error = "offline"
    chat.imageImportError = "earlier failure"
    chat.cancelImageImports()
    precondition(chat.canSend && chat.error == "offline" && chat.imageImportError == "earlier failure")
    chat.enqueueImageImport { await withCheckedContinuation { fresh = $0 } }
    chat.enqueueImageImport { order.append(4) }
    try await wait { fresh != nil }
    stale?.resume()
    try await wait { returned }
    precondition(chat.importingImages && !chat.canSend && order.last == 3)
    fresh?.resume()
    try await wait { !chat.importingImages }
    precondition(order.last == 4 && chat.canSend && chat.draft == "first" && chat.error == "offline")

    // Cancelling before launch and closing during a decode must both
    // discard queued work, including attempts to enqueue after close.
    other.enqueueImageImport { preconditionFailure("cancel before launch") }
    other.cancelImageImports()
    precondition(!other.hasDraft && !other.importingImages)
    gate = nil
    returned = false
    other.enqueueImageImport {
      await withCheckedContinuation { gate = $0 }
      precondition(Task.isCancelled)
      returned = true
    }
    other.enqueueImageImport { preconditionFailure("closed chat drained its queue") }
    try await wait { gate != nil }
    other.close()
    other.enqueueImageImport { preconditionFailure("closed chat accepted a paste") }
    gate?.resume()
    try await wait { returned }
    precondition(!other.importingImages && !other.hasDraft && !chat.importingImages)
    print("PASS per-chat image order, send guard, cancellation, late decoder and closed chat")
  }

  #if !HISTORY_OFFLINE
  // A copied paginated rollout has no thread_history database. Opening it
  // must not silently present an empty conversation or submit the draft.
  @MainActor static func checkPaginatedRestore(_ fixture: URL) async throws {
    let id = "019b5e88-5123-751b-8de8-323456789010"
    let turn = "019b5e88-5123-751b-8de8-323456789011"
    let timestamp = "2026-12-25T10:00:00.000Z"
    let folder = fixture.appendingPathComponent("sessions/2026/12/25")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let cwd = fixture.deletingLastPathComponent().path
    let user: JSON = ["type": "UserMessage", "id": "uid", "content": [
      ["type": "text", "text": "Test fixture", "text_elements": []] as JSON,
    ]]
    let reply: JSON = ["type": "AgentMessage", "id": "end",
      "content": [["type": "Text", "text": "Done"]]]
    let records: [(String, JSON)] = [
      ("session_meta", ["id": id, "timestamp": timestamp, "cwd": cwd, "originator": "codex_cli_rs",
        "cli_version": "0.180.0", "source": "cli", "model_provider": "openai", "history_mode": "paginated"]),
      ("event_msg", ["type": "task_started", "turn_id": turn]),
      ("response_item", ["type": "message", "role": "user",
        "content": [["type": "input_text", "text": "Test fixture"]]]),
      ("event_msg", ["type": "item_completed", "thread_id": id, "turn_id": turn, "item": user]),
      ("event_msg", ["type": "item_completed", "thread_id": id, "turn_id": turn, "item": reply]),
      ("event_msg", ["type": "task_complete", "turn_id": turn, "last_agent_message": "Done"]),
    ]
    var data = Data()
    for (ordinal, record) in records.enumerated() {
      data.append(try JSONSerialization.data(withJSONObject: [
        "ordinal": ordinal, "timestamp": timestamp, "type": record.0, "payload": record.1,
      ] as JSON))
      data.append(10)
    }
    try data.write(to: folder.appendingPathComponent("rollout-2026-12-25T10-00-00-\(id).jsonl"))

    let session = Session(id: id, title: "Test fixture", cwd: cwd)
    let draft = "  未发送 e\u{301}\r\n"
    @MainActor func checkUnsent(_ chat: Chat, _ expected: String) {
      precondition(chat.draft.utf8.elementsEqual(expected.utf8))
      precondition(!chat.running && chat.activeTurn.isEmpty && chat.pendingUser == nil)
      precondition(chat.promptReceipt == nil && chat.promptID.isEmpty)
    }
    @MainActor func checkMessages(_ chat: Chat) {
      precondition(chat.ready && !chat.needsHistoryRestore && chat.historyReady, chat.error)
      precondition(chat.lines.map(\.id) == [turn + "/uid", turn + "/end"])
      precondition(chat.lines.map(\.text) == ["Test fixture", "Done"])
      precondition(chat.lines[0].kind == .user && chat.lines[1].kind == .agent)
    }
    let chat = Chat(.codex, session, cwd)
    chat.draft = draft
    await chat.open()
    precondition(chat.needsHistoryRestore && !chat.ready && !chat.canSend, chat.error)
    precondition(chat.lines.isEmpty && !chat.attached)
    checkUnsent(chat, draft)
    await chat.restoreHistory()
    checkMessages(chat)
    checkUnsent(chat, draft)
    chat.close()

    let reopened = Chat(.codex, session, cwd)
    defer { reopened.close() }
    await reopened.open()
    checkMessages(reopened)
    checkUnsent(reopened, "")
    print("PASS cold paginated history, explicit restore, unsent draft and ordinary reopen")
  }
  #endif

  @MainActor static func main() async throws {
    signal(SIGPIPE, SIG_IGN)
    let old = ProcessInfo.processInfo.environment
    guard CommandLine.arguments.count == 2, let path = old["CODEX_HOME"] else { exit(1) }
    let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let fixture = root.appendingPathComponent("fixture", isDirectory: true)
    guard URL(fileURLWithPath: path).resolvingSymlinksInPath().path == fixture.resolvingSymlinksInPath().path,
      try FileManager.default.contentsOfDirectory(atPath: path).isEmpty
    else { throw Issue("History test requires an empty isolated CODEX_HOME") }
    #if !HISTORY_OFFLINE
    if old["TANDEM_TEST_PAGINATED"] == "1" {
      try await checkPaginatedRestore(fixture)
      return
    }
    #endif
    checkAsyncQuestions()
    checkReviewReplay()
    checkUnsentResume()
    try await checkImageImports()
    checkInterruptedCommand()
    checkInterruptedTools()
    checkOrderedHistory()
    checkHistoryWindow(stress: old["TANDEM_HISTORY_WINDOW_STRESS"] == "1")
    checkPromptPhotos()
    await checkPreparedHistory()
    #if HISTORY_OFFLINE
    try await RecentCacheChecks.run(in: root)
    try await ActivityFilterChecks.run()
    #else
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
    let windowStress = old["TANDEM_HISTORY_WINDOW_STRESS"] == "1"
    for i in 0..<(windowStress ? 248 : 100) { try record(i) }
    let log = d.appendingPathComponent("rollout-2026-12-25T10-00-00-" + id + ".jsonl")
    try data.write(to: log)
    let c = Chat(.codex, Session(id: id, title: "Test", cwd: "/tmp"), "/tmp")
    defer { c.close() }
    let start = DispatchTime.now().uptimeNanoseconds
    var elapsed = 0.0
    #if canImport(Combine)
    let token = c.transcript.$value.sink { _ in
      if elapsed == 0 && !c.lines.isEmpty {
        elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
      }
    }
    #endif
    await c.open()
    #if canImport(Combine)
      token.cancel()
    #else
      elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    #endif
    print(
      "first page", c.ready, c.error, c.lines.count, c.lines.first?.text ?? "-",
      c.lines.last?.text ?? "-", elapsed, "ms", c.lastStatus)
    if windowStress {
      guard c.ready, !c.usesFullHistory, !c.rpc.shared, c.lines.count == 16 else {
        throw Issue("Window stress requires a paginated fixture server")
      }
      let first = c.earlier
      for _ in 0..<15 {
        guard await c.readHistoryPage(restore: false, mayTrim: { true }) else { throw Issue(c.olderError) }
      }
      precondition(c.earlier.isEmpty && c.historyWindow.gapPages == 5 && c.lines.count == 336)
      for _ in 0..<5 {
        guard await c.readHistoryPage(restore: true, mayTrim: { true }) else { throw Issue(c.gapError) }
      }
      precondition(c.historyWindow.gap == nil && c.lines.count == 336)
      for i in 0..<168 {
        precondition(c.lines[i * 2].text == "Test \(80 + i)" && c.lines[i * 2 + 1].text == "Answer \(80 + i)")
      }
      guard await c.readHistoryPage(restore: false, mayTrim: { true }) else { throw Issue(c.olderError) }
      c.returnToRecentHistory()
      precondition(c.lines.count == 16 && c.earlier == first)
      print("PASS CLI cursor rotation, reverse reads and return to latest")
      return
    }
    if c.usesFullHistory {
      // Codex 0.130 gates turns/list on experimentalApi. Keep checking the
      // complete transcript and recovery below when using thread/read.
      guard c.ready, c.lines.count == 200, c.earlier.isEmpty else { exit(2) }
      print("PASS full history fallback", c.lines.count)
    } else {
      guard c.ready, c.lines.count == 16, c.lines.first?.text == "Test 92",
        c.lines.last?.text == "Answer 99", !c.earlier.isEmpty
      else { exit(2) }
      guard await c.older() else { exit(3) }
      let cursor = c.earlier
      precondition(!cursor.isEmpty && c.lines.count == 48)
      let latest = try await HistoryPage.read(c.rpc, id: id)
      c.accept(latest)
      precondition(c.earlier == cursor && c.lines.count == 48)
      var n = 1
      while !c.earlier.isEmpty && n < 9 {
        guard await c.older(), c.olderError.isEmpty else {
          print(c.olderError)
          exit(3)
        }
        n += 1
      }
      print("history", c.lines.count, n)
    }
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
    #if os(Linux)
      // Linux Foundation can launch the server with SIGTERM blocked.
      // Closing just this fixture's stdin exercises the real read-side EOF.
      guard oldRPC.process.environment?["CODEX_HOME"] == path,
        let input = oldRPC.process.standardInput as? Pipe else { throw Issue("Not the fixture CLI") }
      try input.fileHandleForWriting.close()
    #else
      oldRPC.process.terminate()
    #endif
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
    // The first eight and the next two pages of sixteen are all newer
    // than our last loaded turn. Find it on the fourth read.
    for i in 117...165 { try record(i) }
    try data.write(to: log, options: .atomic)
    let preservedDraft = c.draft
    c.reconcile(force: true)
    try await waitFor { c.link != .refreshing }
    precondition(c.ready && c.link == .normal && c.earlier.isEmpty && c.lines.count == 332)
    for i in 0...165 {
      precondition(c.lines[2 * i].text == "Test \(i)" && c.lines[2 * i + 1].text == "Answer \(i)")
    }
    precondition(c.draft == preservedDraft && c.lastStatus == "completed")
    print(c.usesFullHistory ? "PASS full refresh, original order, draft and completion"
      : "PASS four-page refresh, original order, draft and completion")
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
    #endif
    let partial = Chat(.codex, nil, "/tmp")
    partial.lines = [Line(id: "active/a", kind: .agent, text: "完整的消息")]
    let item: JSON = ["id": "a", "type": "agentMessage", "text": "完整"]
    partial.accept(HistoryPage([["id": "active", "status": "inProgress", "items": [item, item]]]))
    precondition(partial.lines.count == 1 && partial.lines[0].text == "完整的消息")
    partial.close()
    let unicode = Chat(.codex, nil, "/tmp")
    func correctedPage(_ text: String) -> HistoryPage {
      let row: JSON = ["id": "a", "type": "agentMessage", "text": text]
      return HistoryPage([["id": "t", "status": "completed", "items": [row]]])
    }
    for spelling in ["é", "e\u{301}", "a\u{340}", "a\u{300}"] {
      let page = correctedPage(spelling)
      let before = unicode.revision
      precondition(unicode.accept(page) && unicode.revision > before)
      precondition(unicode.lines[0].text.utf8.elementsEqual(spelling.utf8))
      let after = unicode.revision
      precondition(unicode.accept(page) && unicode.revision == after)
    }
    unicode.close()
    // Reloading only the latest turns must also handle interleaved old
    // items, repeated IDs and a history cursor unrelated to this page.
    let reloaded = Chat(.codex, nil, "/tmp")
    let fixturePrefix = Line(id: "p/0", kind: .user, text: "保留")
    let interleaved = Line(id: "other/m", kind: .agent, text: "插入")
    let liveQuestion = Line(id: "t/q", kind: .user, text: "提问",
      photos: [Attachment(data: Data([1, 2, 3]))])
    reloaded.lines = [
      fixturePrefix, liveQuestion, interleaved,
      Line(id: "t/r", kind: .agent, text: "e\u{301}后续"),
      Line(id: "t/r", kind: .agent, text: "过时"),
      Line(id: "t/extra", kind: .agent, text: "正在生成"),
    ]
    reloaded.earlier = "kept"
    let q: JSON = ["type": "userMessage", "id": "q", "content": [["type": "text", "text": "提问"]]]
    let r: JSON = ["type": "agentMessage", "id": "r", "text": "e"]
    var tailPage = HistoryPage([["id": "t", "status": "inProgress", "items": [q, r, r]]])
    tailPage.next = "newer"
    let reloadedStamp = reloaded.revision
    precondition(reloaded.accept(tailPage) && reloaded.revision == reloadedStamp + 1)
    precondition(reloaded.earlier == "kept" && reloaded.lastStatus == "inProgress")
    precondition(reloaded.lines.map(\.id) == ["p/0", "other/m", "t/q", "t/r", "t/extra"])
    precondition(reloaded.lines[2].photos.first?.id == liveQuestion.photos.first?.id)
    precondition(reloaded.lines[3].text.utf8.elementsEqual("e\u{301}后续".utf8))
    tailPage = HistoryPage([["id": "t", "status": "completed", "items": [r, q]]])
    precondition(reloaded.accept(tailPage) && reloaded.revision == reloadedStamp + 2)
    precondition(reloaded.lines.map(\.id) == ["p/0", "other/m", "t/r", "t/q"])
    precondition(reloaded.lines[2].text == "e" && reloaded.lines[3].photos.first?.id == liveQuestion.photos.first?.id)
    let priorLines = reloaded.lines
    tailPage.durations["t"] = 17
    reloaded.olderError = "stale"
    precondition(reloaded.accept(tailPage) && reloaded.revision == reloadedStamp + 2)
    precondition(reloaded.earlier.isEmpty && reloaded.olderError.isEmpty && reloaded.durations["t"] == 17)
    tailPage.lines[0].text = "e\u{301}"
    precondition(reloaded.accept(tailPage) && reloaded.revision == reloadedStamp + 3)
    precondition(priorLines[2].text == "e" && reloaded.lines[2].text.utf8.elementsEqual("e\u{301}".utf8))
    precondition(!reloaded.accept(HistoryPage([])) && reloaded.revision == reloadedStamp + 3)
    for value in ["", "a", "/item", "t/q", "会话/1", "t/\u{301}q/end", "\u{600}/a/b"] {
      let derived = Line(id: value, kind: .agent, text: "").turnID
      precondition(derived.utf8.elementsEqual(String(value.prefix { $0 != "/" }).utf8))
    }
    reloaded.close()
    // Replayed prefixes may stop before the last grapheme has finished.
    // A final correction must still be accepted, including a shorter one.
    let replay = Chat(.codex, nil, "/tmp")
    replay.sessionID = "fixture"
    replay.running = true
    func publish(_ method: String, _ value: String) {
      let row: JSON = ["id": "r", "type": "agentMessage", "text": value]
      replay.event(method, ["threadId": "fixture", "turnId": "t", "item": row], nil)
    }
    publish("item/started", "e")
    let initialStamp = replay.revision
    replay.event("item/agentMessage/delta",
      ["threadId": "fixture", "turnId": "t", "itemId": "r", "delta": "\u{301}后续"], nil)
    publish("item/started", "e")
    precondition(replay.lines[0].text.utf8.elementsEqual("e\u{301}后续".utf8))
    precondition(replay.revision == initialStamp + 1)
    let earlierItem: JSON = ["id": "r", "type": "agentMessage", "text": "e"]
    replay.accept(HistoryPage([["id": "t", "status": "inProgress", "items": [earlierItem]]]))
    precondition(replay.revision == initialStamp + 1)
    let terminal = HistoryPage([["id": "t", "status": "completed", "items": [earlierItem]]])
    replay.prepend(terminal)  // A cursor overlap cannot close the live reply.
    publish("item/completed", "e")
    precondition(replay.lines[0].text == "e")
    precondition(replay.accept(terminal))
    replay.event("item/agentMessage/delta",
      ["threadId": "fixture", "turnId": "t", "itemId": "late", "delta": "obsolete"], nil)
    precondition(replay.lines.count == 1 && replay.lines[0].text == "e")
    replay.close()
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
