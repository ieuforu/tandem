import Observation
import SwiftUI

// Compare the incremental timeline with a fresh projection of the same chat.
@main struct ToolStreamTest {
  @MainActor private static func present(_ window: NSWindow) {
    if CommandLine.arguments.contains("--headless") {
      precondition(!window.isVisible && !window.isKeyWindow)
    } else {
      window.orderFront(nil)
    }
  }

  @MainActor static func checkTimes() {
    func page(_ ms: Int?, completedAt: Int? = nil) -> HistoryPage {
      let items: [JSON] = [
        ["id": "a", "type": "commandExecution", "command": "fixture", "status": "completed"],
        ["id": "r", "type": "agentMessage", "text": "说明"],
        ["id": "b", "type": "commandExecution", "command": "fixture", "status": "completed"],
      ]
      var turn: JSON = ["id": "timed", "status": "completed", "items": items]
      if let ms { turn["durationMs"] = ms }
      if let completedAt { turn["completedAt"] = completedAt }
      return HistoryPage([turn])
    }
    let chat = Chat(.codex, nil, "/tmp")
    chat.ready = true
    precondition(chat.accept(page(nil)))
    let feed = FeedScroll(chat, saved: nil)
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: 600),
      styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = feed
    window.alphaValue = 0
    present(window)
    defer { window.orderOut(nil); chat.close() }
    let state = Timeline(chat: chat, pending: nil, arriving: nil, phase: .done,
      jump: 0, footer: 86, follow: .constant(true))
    let memory = Timeline.memory(chat.id)
    memory.expanded.insert("timed/a")
    feed.update(state) { _ in }
    feed.layoutSubtreeIfNeeded()
    guard let (host, label) = feed.mountedTime("m/timed/a") else { preconditionFailure("missing summary") }
    precondition(label.text == nil && feed.mountedTime("m/timed/b") == nil)
    let revision = chat.revision
    var broad = 0
    let token = chat.objectWillChange.sink { broad += 1 }
    defer { token.cancel() }
    for (ms, expected, notify) in [
      (2000, "本轮 2 秒", true), (75000, "本轮 1 分 15 秒", true),
      (75000, "本轮 1 分 15 秒", false), (75999, "本轮 1 分 15 秒", false),
    ] {
      let notice = DispatchSemaphore(value: 0)
      _ = withObservationTracking { label.text } onChange: { notice.signal() }
      feed.isHidden = ms == 75000 && notify
      precondition(chat.accept(page(ms)))
      precondition((notice.wait(timeout: .now()) == .success) == notify)
      feed.isHidden = false
      feed.resumeDisplay()
      feed.update(state) { _ in }
      precondition(label.text == expected && feed.mountedTime("m/timed/a")?.0 === host)
      precondition(memory.expanded.contains("timed/a") && chat.revision == revision && broad == 0)
    }
    print("PASS timing correction, hidden summary, stable row and no whole-chat notification")
    let footer = ReplyFooter(chat: chat, messageID: "timed/r", turn: "timed")
    precondition(footer.completedAt == nil)
    let observed = DispatchSemaphore(value: 0)
    _ = withObservationTracking { footer.completedAt } onChange: { observed.signal() }
    let end = Calendar.current.date(bySettingHour: 17, minute: 7, second: 0, of: Date())!
    precondition(chat.accept(page(75999, completedAt: Int(end.timeIntervalSince1970))))
    precondition(observed.wait(timeout: .now()) == .success && footer.completedAt == end)
    precondition(end.formatted(ReplyFooter.clock) == "17:07")
    precondition(chat.revision == revision && broad == 0 && feed.replyFooterIDs == ["a/timed/r/0"])
    precondition(chat.accept(page(75999)) && footer.completedAt == end)
    print("PASS missing and late reply times, 24-hour clock and metadata-only update")
  }

  @MainActor static func checkWorkBoundaries() {
    let chat = Chat(.codex, nil, "/tmp")
    defer { chat.close() }
    chat.ready = true
    let feed = FeedScroll(chat, saved: nil)
    func update(_ phase: ReplyState) {
      feed.update(Timeline(chat: chat, pending: nil, arriving: nil, phase: phase,
        jump: 0, footer: 86, follow: .constant(true))) { _ in }
    }
    let header = WorkDisclosure(chat: chat, turn: "t", expanded: false, toggle: {})
    precondition(header.title == "执行过程")
    for (seconds, text) in [(4, "4s"), (60, "1m"), (136, "2m 16s")] {
      chat.durations["t"] = seconds
      precondition(header.title == "Worked for " + text)
    }
    chat.lines = [Line(id: "t/q", kind: .user, text: "检查"),
      Line(id: "t/a", kind: .agent, text: "进度"), Line(id: "t/s", kind: .tool, text: "日志")]
    update(.done)
    precondition(feed.projectedOffset(for: "m/t/s") != nil)
    chat.lines.append(Line(id: "t/r", kind: .agent, text: "未完成"))
    for phase in [ReplyState.failed, .stopped, .unknown] {
      update(phase)
      precondition(feed.projectedOffset(for: "m/t/s") != nil && feed.renderedText(for: "t/a") == "进度")
    }
    chat.lines += [Line(id: "u/q", kind: .user, text: "再试"),
      Line(id: "u/s", kind: .tool, text: "第一次"),
      Line(id: "u/next", kind: .user, text: "补充"),
      Line(id: "u/step", kind: .agent, text: "第二次"),
      Line(id: "u/cmd", kind: .tool, text: "日志"),
      Line(id: "u/final", kind: .agent, text: "最终答复")]
    update(.done)
    precondition(feed.projectedOffset(for: "m/t/s") != nil && feed.projectedOffset(for: "m/u/next") != nil)
    precondition(feed.projectedOffset(for: "work/m/u/cmd") != nil && feed.renderedText(for: "u/step").isEmpty)
    precondition(feed.renderedText(for: "u/final") == "最终答复")
    print("PASS duration fallback, unfinished work, interrupted turns and user steering boundaries")
  }

  @MainActor static func checkInspectedWork() {
    let session = Session(id: "fixture", title: "fixture", cwd: "/tmp")
    let chat = Chat(.codex, session, "/tmp"), peer = Chat(.codex, nil, "/tmp")
    defer { chat.close(); peer.close(); Timeline.trim([]) }
    chat.ready = true
    chat.historyReady = true
    chat.running = true
    chat.activeTurn = "t"
    chat.lines = [Line(id: "t/q", kind: .user, text: "问题"),
      Line(id: "t/start", kind: .tool, text: "准备"),
      Line(id: "t/note", kind: .agent, text: "开始检查"),
      Line(id: "t/s", kind: .tool, text: "swift test", activity: .init(kind: .shell, state: .done)),
      Line(id: "t/log", kind: .tool, text: "swift test\n" + String(repeating: "输出\n", count: 25),
        activity: .init(kind: .shell, state: .done))]
    let memory = Timeline.memory(chat.id)
    memory.expanded.insert("t/s")
    memory.details.insert("t/log")
    let id = "m/t/s", header = "work/m/t/start"
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: 680),
      styleMask: .borderless, backing: .buffered, defer: false)
    let control = ReturnControl()
    var feed = FeedScroll(chat, saved: nil)
    func show(_ phase: ReplyState) {
      window.contentView = feed
      feed.update(Timeline(chat: chat, pending: nil, arriving: nil, phase: phase,
        jump: 0, footer: 86, follow: .constant(true), returnControl: control)) { _ in }
      feed.layoutSubtreeIfNeeded()
      precondition(!window.isVisible)
    }
    func command() -> NSHostingView<TimelineRowView> {
      let hosts = feed.documentView!.subviews.compactMap { $0 as? NSHostingView<TimelineRowView> }
      return hosts.first { $0.rootView.row.id == id }!
    }
    show(.working)
    command().rootView.disclose()
    let top = command().frame.minY - feed.y
    precondition(command().frame.height > 190 && feed.reading?.id == id)
    // Remount before a short chat has filled its viewport.
    feed = FeedScroll(chat, saved: feed.reading)
    show(.working)
    precondition(feed.reading?.id == id && command().frame.height > 190)
    let answer = String(repeating: "完成🙂\n\n", count: 60)
    chat.event("item/completed", ["threadId": "fixture", "turnId": "t",
      "item": ["type": "agentMessage", "id": "a", "text": answer]], nil)
    show(.working)
    chat.event("turn/completed", ["threadId": "fixture",
      "turn": ["id": "t", "status": "completed", "durationMs": 65000] as JSON], nil)
    show(.done)
    precondition(feed.projectedOffset(for: header) != nil && feed.visibleIDs.contains(id))
    precondition(abs(command().frame.minY - feed.y - top) < 1 && command().frame.height > 190)
    feed.toggleWork(header)
    precondition(feed.projectedOffset(for: id) == nil)
    feed.toggleWork(header)
    precondition(command().frame.height > 190 && feed.renderedText(for: "t/a") == answer)
    precondition(feed.returnToLatest() && feed.reading == nil && abs(feed.maximum - feed.y) < 1)
    peer.lines = chat.lines
    let other = FeedScroll(peer, saved: nil)
    other.update(Timeline(chat: peer, pending: nil, arriving: nil, phase: .done,
      jump: 0, footer: 86, follow: .constant(true))) { _ in }
    precondition(other.projectedOffset(for: header) != nil && other.projectedOffset(for: id) == nil)
    print("PASS inspected commands, nested output, remount, settlement, disclosure, return and tab isolation")
  }

  @MainActor static func checkReplyChanges() {
    let chat = Chat(.codex, Session(id: "fixture", title: "fixture", cwd: "/tmp"), "/tmp")
    defer { chat.close() }
    chat.ready = true
    let feed = FeedScroll(chat, saved: nil)
    func update(_ phase: ReplyState, _ expected: [String]) {
      let state = Timeline(chat: chat, pending: nil, arriving: nil, phase: phase,
        jump: 0, footer: 86, follow: .constant(true))
      feed.update(state) { _ in }
      let reference = FeedScroll(chat, saved: nil)
      reference.update(state) { _ in }
      precondition(feed.replyChangeIDs == expected && feed.matchesProjection(reference))
    }
    func edit(_ turn: String, _ status: String) -> Line {
      let change: JSON = ["path": "file.swift", "kind": ["type": "add"], "diff": "let x = 1\n"]
      return Chat.line(["type": "fileChange", "id": "change", "status": status, "changes": [change]], turn: turn)!
    }
    // The last visible answer can span multiple Markdown slices. Mid-turn
    // steering must not detach edits from before the second user message.
    chat.lines = [
      Line(id: "a/u", kind: .user, text: "问题"), edit("a", "completed"),
      Line(id: "a/step", kind: .agent, text: "说明"), Line(id: "a/steer", kind: .user, text: "继续"),
      Line(id: "a/r", kind: .agent, text: "结果\n\n" + String(repeating: "一段文字\n\n", count: 100)),
      Line(id: "b/u", kind: .user, text: "下一个"), edit("b", "failed"),
      Line(id: "b/r", kind: .agent, text: "未修改"),
    ]
    let replay = chat.lines
    var scanner = ReplySlices()
    let last = scanner.render(replay[4].text).count - 1
    let history = ["a/a/r/\(last)"]
    update(.done, history)
    chat.running = true
    chat.activeTurn = "c"
    chat.lines += [Line(id: "c/u", kind: .user, text: "新的"), Line(id: "c/r", kind: .agent, text: "完成")]
    let patch = "diff --git a/example b/example\n--- a/example\n+++ b/example\n@@ -1 +1 @@\n-old\n+new\n"
    chat.event("turn/diff/updated", ["turnId": "c", "threadId": "fixture", "diff": patch], nil)
    update(.working, history)
    chat.event("turn/completed", ["threadId": "fixture", "turn": ["id": "c", "status": "completed"]], nil)
    update(.done, history + ["a/c/r/0"])
    chat.running = true
    chat.activeTurn = "d"
    chat.lines.append(Line(id: "d/u", kind: .user, text: "继续"))
    update(.working, history + ["a/c/r/0"])
    print("PASS one diff per reply through steering, failed edits, streaming, settlement and later prompts")
  }

  @MainActor static func checkFirstReply() {
    let chat = Chat(.codex, Session(id: "fixture", title: "fixture", cwd: "/tmp"), "/tmp")
    chat.ready = true
    chat.running = true
    chat.activeTurn = "t"
    chat.lines = [Line(id: "t/q", kind: .user, text: "问题")]
    let feed = FeedScroll(chat, saved: nil)
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: 650),
      styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = feed
    window.alphaValue = 0
    present(window)
    defer { window.orderOut(nil); chat.close() }
    func event(_ method: String, _ body: JSON) {
      var params = body
      params["turnId"] = "t"
      params["threadId"] = "fixture"
      chat.event(method, params, nil)
    }
    func update(_ phase: ReplyState = .working) {
      let state = Timeline(chat: chat, pending: nil, arriving: nil, phase: phase,
        jump: 0, footer: 86, follow: .constant(true))
      feed.update(state) { _ in }
      feed.layoutSubtreeIfNeeded()
      let reference = FeedScroll(chat, saved: nil)
      reference.update(state) { _ in }
      precondition(feed.matchesProjection(reference))
    }
    update()
    event("item/completed", ["item": ["id": "s", "type": "commandExecution",
      "status": "completed", "command": "fixture"]])
    update()
    guard let (_, clock) = feed.mountedTime("m/t/s") else { preconditionFailure("missing tool") }
    precondition(clock.text == nil)
    event("item/started", ["item": ["id": "a", "type": "agentMessage", "text": "a"]])
    for part in ["中", "🙂"] {
      event("item/agentMessage/delta", ["itemId": "a", "delta": part])
      chat.flushText()
    }
    update()
    precondition(feed.insertedReplies == 1 && feed.renderedText(for: "t/a") == "a中🙂")
    event("item/completed", ["item": ["id": "a", "type": "agentMessage", "text": "a中🙂"]])
    let change: JSON = ["path": "example", "kind": ["type": "add"], "diff": "new\n"]
    event("item/completed", ["item": ["id": "f", "type": "fileChange", "status": "completed", "changes": [change]] as JSON])
    update()
    event("item/agentMessage/delta", ["itemId": "b", "delta": "完成"])
    update()
    precondition(feed.insertedReplies == 2 && feed.mountedTime("m/t/f") == nil)
    precondition(feed.replyFooterIDs.isEmpty)
    feed.isHidden = true
    event("item/completed", ["item": ["id": "b", "type": "agentMessage", "text": "完成"]])
    event("turn/completed", ["turn": ["id": "t", "status": "completed",
      "durationMs": 65000, "completedAt": 1_800_000_123] as JSON])
    feed.isHidden = false
    feed.resumeDisplay()
    update(.done)
    precondition(feed.settledReplies == 1 && clock.text == "本轮 1 分 5 秒")
    precondition(feed.replyFooterIDs == ["a/t/b/0"] && feed.replyChangeIDs == ["a/t/b/0"])
    precondition(chat.completionTimes["t"] == Date(timeIntervalSince1970: 1_800_000_123))
    let work = "work/m/t/s"
    precondition(feed.projectedOffset(for: work) != nil)
    precondition(feed.projectedOffset(for: "m/t/s") == nil && feed.projectedOffset(for: "m/t/f") == nil)
    precondition(feed.renderedText(for: "t/a").isEmpty && feed.renderedText(for: "t/b") == "完成")
    feed.toggleWork(work)
    update(.done)
    precondition(feed.projectedOffset(for: "m/t/s") != nil && feed.projectedOffset(for: "m/t/f") != nil)
    precondition(feed.renderedText(for: "t/a") == "a中🙂" && feed.renderedText(for: "t/b") == "完成")
    precondition(feed.replyFooterIDs == ["a/t/b/0"] && feed.replyChangeIDs == ["a/t/b/0"])
    feed.toggleWork(work)
    update(.done)
    precondition(feed.projectedOffset(for: "m/t/s") == nil && feed.renderedText(for: "t/a").isEmpty)
    print("PASS streaming stays visible, hidden settlement folds tools and commentary, disclosure round trip")
  }

  @MainActor static func checkBatchedReply() {
    for mode in ["same frame", "hidden", "catch up", "finished", "overlap", "still active",
      "catch up active", "stdout before display", "hidden correction", "completed before display"] {
      let chat = Chat(.codex, Session(id: "fixture", title: "fixture", cwd: "/tmp"), "/tmp")
      chat.ready = true
      chat.running = true
      chat.activeTurn = "t"
      chat.lines = [Line(id: "t/q", kind: .user, text: "问题")]
      let feed = FeedScroll(chat, saved: nil)
      let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: 650),
        styleMask: .borderless, backing: .buffered, defer: false)
      window.contentView = feed
      window.alphaValue = 0
      present(window)
      defer { window.orderOut(nil); chat.close() }
      func event(_ method: String, _ fields: JSON) {
        var p = fields
        p["turnId"] = "t"
        p["threadId"] = "fixture"
        chat.event(method, p, nil)
      }
      func update(_ phase: ReplyState) {
        let state = Timeline(chat: chat, pending: nil, arriving: nil, phase: phase,
          jump: 0, footer: 88, follow: .constant(true))
        feed.update(state) { _ in }
        feed.layoutSubtreeIfNeeded()
        let other = FeedScroll(chat, saved: nil)
        other.update(state) { _ in }
        precondition(feed.matchesProjection(other), mode)
      }
      var first = ""
      if mode == "catch up" || mode == "catch up active" {
        event("item/agentMessage/delta", ["itemId": "first", "delta": "e"])
        update(.working)
        let extra = "\u{301}\r\n\n" + String(repeating: "段落\n\n", count: 150)
        event("item/agentMessage/delta", ["itemId": "first", "delta": extra])
        first = "e" + extra
        event("item/completed", ["item": ["type": "agentMessage", "id": "first", "text": first]])
        if mode == "catch up active" {
          event("item/started", ["item": ["type": "commandExecution", "id": "s",
            "command": "fixture", "status": "inProgress"]])
        }
      } else {
        event("item/started", ["item": ["type": "commandExecution", "id": "s",
          "command": "fixture", "status": "inProgress"]])
        update(.working)
      }
      let overlap = mode == "overlap" || mode == "still active" || mode == "catch up active"
      let late = mode == "stdout before display" || mode == "completed before display"
      if mode == "hidden correction" {
        event("item/completed", ["item": ["type": "commandExecution", "id": "s",
          "command": "fixture", "status": "completed", "aggregatedOutput": "A\nB\n"]])
      } else if !overlap && !late {
        event("item/completed", ["item": ["type": "commandExecution", "id": "s",
          "command": "fixture", "status": "completed"]])
      }
      let hidden = mode == "hidden" || mode == "hidden correction"
      if hidden || mode == "finished" { update(.working) }
      if hidden { feed.isHidden = true }
      event("item/agentMessage/delta", ["itemId": "a", "delta": "答"])
      if late {
        event("item/commandExecution/outputDelta", ["itemId": "s", "delta": "A\nB\n"])
      } else if mode == "hidden correction" {
        event("item/completed", ["item": ["type": "commandExecution", "id": "s",
          "command": "fixture", "status": "completed", "aggregatedOutput": ""]])
      }
      if overlap {
        update(.working)
        event("item/commandExecution/outputDelta", ["itemId": "s", "delta": "A\n"])
        chat.flushText()
        update(.working)
        precondition(feed.overlappingUpdates == 1)
        event("item/commandExecution/outputDelta", ["itemId": "s", "delta": "B\n"])
      }
      for part in ["中", "🙂", "\r", "\n"] {
        event("item/agentMessage/delta", ["itemId": "a", "delta": part])
        chat.flushText()
      }
      if overlap {
        update(.working)
        precondition(feed.overlappingUpdates == 2 && chat.lines.dropLast().last?.text == "fixture\nA\nB\n")
        if mode == "overlap" {
          event("item/completed", ["item": ["type": "commandExecution", "id": "s",
            "command": "fixture", "status": "completed", "aggregatedOutput": ""]])
          update(.working)
          precondition(feed.overlappingUpdates == 3 && chat.lines.dropLast().last?.text == "fixture\n")
        }
      }
      let text = "答中🙂\r\n"
      event("item/completed", ["item": ["type": "agentMessage", "id": "a", "text": text]])
      if mode == "same frame" || mode == "stdout before display" { update(.working) }
      if late {
        precondition(chat.lines.dropLast().last?.text == "fixture\nA\nB\n")
        event("item/completed", ["item": ["type": "commandExecution", "id": "s",
          "command": "fixture", "status": "completed", "aggregatedOutput": "A\n"]])
      }
      event("turn/completed", ["turn": ["id": "t", "status": "completed", "durationMs": 65000] as JSON])
      if hidden {
        feed.isHidden = false
        feed.resumeDisplay()
      }
      update(.done)
      if late { precondition(chat.lines.dropLast().last?.text == "fixture\nA\n") }
      if mode == "hidden correction" { precondition(chat.lines.dropLast().last?.text == "fixture\n") }
      precondition(feed.projectedOffset(for: "work/m/t/s") != nil && feed.projectedOffset(for: "m/t/s") == nil, mode)
      if !first.isEmpty {
        precondition(feed.renderedText(for: "t/first").isEmpty, mode)
        feed.toggleWork("work/m/t/s")
        precondition(feed.renderedText(for: "t/first").utf8.elementsEqual(first.utf8), mode)
      }
      if overlap { precondition(feed.overlappingUpdates == 3, mode) }
      precondition(feed.insertedReplies == 1 && feed.renderedText(for: "t/a").utf8.elementsEqual(text.utf8), mode)
      let header = WorkDisclosure(chat: chat, turn: "t", expanded: false, toggle: {})
      precondition(header.title == "Worked for 1m 5s", mode)
    }
    print("PASS command, first reply and completed turn in one projection")
  }

  @MainActor static func checkReplyCorrection() {
    let chat = Chat(.codex, Session(id: "fixture", title: "fixture", cwd: "/tmp"), "/tmp")
    chat.ready = true
    chat.running = true
    chat.activeTurn = "t"
    chat.lines = (0..<60).map { Line(id: "past/\($0)", kind: .agent, text: "历史 \($0)") }
    chat.lines.append(Line(id: "t/q", kind: .user, text: "问题"))
    let feed = FeedScroll(chat, saved: nil)
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: 650),
      styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = feed
    window.alphaValue = 0
    present(window)
    defer { window.orderOut(nil); chat.close() }
    func item(_ text: String, final: Bool = false) {
      chat.event(final ? "item/completed" : "item/started", [
        "threadId": "fixture", "turnId": "t",
        "item": ["type": "agentMessage", "id": "a", "text": text]], nil)
    }
    func show(_ phase: ReplyState = .working, jump: Int = 0) {
      let state = Timeline(chat: chat, pending: nil, arriving: nil, phase: phase,
        jump: jump, footer: 88, follow: .constant(true))
      feed.update(state) { _ in }
      feed.layoutSubtreeIfNeeded()
      let other = FeedScroll(chat, saved: nil)
      other.update(state) { _ in }
      precondition(feed.matchesProjection(other))
    }
    show()
    item("")
    item(String(repeating: "旧段落🙂\r\n\r\n", count: 600))
    show()
    precondition(feed.insertedReplies == 1)
    feed.contentView.scroll(to: NSPoint(x: 0, y: feed.maximum - 3200))
    feed.reflectScrolledClipView(feed.contentView)
    guard let prior = feed.reading, prior.id.hasPrefix("a/t/a/"), prior.id != "a/t/a/0"
    else { preconditionFailure("expected a later Markdown piece") }
    item("a\u{340}")
    show()
    guard let clamped = feed.reading else { preconditionFailure("shortening resumed following") }
    precondition(feed.revisedReplies == 1 && feed.renderedText(for: "t/a").utf8.elementsEqual("a\u{340}".utf8))
    let suffix = String(repeating: "追加🙂\n\n", count: 180)
    chat.event("item/agentMessage/delta", ["threadId": "fixture", "turnId": "t", "itemId": "a", "delta": suffix], nil)
    chat.flushText()
    show()
    precondition(feed.reading?.id == clamped.id && abs((feed.reading?.offset ?? .infinity) - clamped.offset) < 1)
    show(jump: 1)
    precondition(feed.reading == nil && abs(feed.maximum - feed.y) < 1)
    let final = "a\u{300}" + suffix
    item(final, final: true)
    chat.event("turn/completed", ["threadId": "fixture",
      "turn": ["id": "t", "status": "completed", "durationMs": 65000] as JSON], nil)
    show(.done, jump: 1)
    precondition(feed.revisedReplies == 2 && feed.renderedText(for: "t/a").utf8.elementsEqual(final.utf8))
    print("PASS reply correction, deleted reading slice, continued output, return and exact UTF-8")
  }

  @MainActor static func checkEarlierReading(coalesced: Bool) {
    let chat = Chat(.codex, Session(id: "fixture", title: "fixture", cwd: "/tmp"), "/tmp")
    chat.ready = true
    chat.running = true
    chat.activeTurn = "t"
    chat.lines = (0..<60).map { Line(id: "prior/\($0)", kind: .agent, text: "历史 \($0)") }
    chat.lines.append(Line(id: "t/q", kind: .user, text: "问题"))
    let feed = FeedScroll(chat, saved: nil)
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: 650),
      styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = feed
    window.alphaValue = 0
    present(window)
    defer { window.orderOut(nil); chat.close() }
    func show(_ jump: Int = 0, allowDeferred: Bool = false) {
      let state = Timeline(chat: chat, pending: nil, arriving: nil, phase: .working,
        jump: jump, footer: 88, follow: .constant(true))
      feed.update(state) { _ in }
      feed.layoutSubtreeIfNeeded()
      if let version = feed.deferredThrough {
        precondition(allowDeferred && version == chat.revision)
        return
      }
      let other = FeedScroll(chat, saved: nil)
      other.update(state) { _ in }
      precondition(feed.matchesProjection(other))
    }
    func delta(_ id: String, _ n: Int) {
      let text = Array(repeating: "|段落|", count: n).joined(separator: "\n\n")
      chat.event("item/agentMessage/delta", ["threadId": "fixture", "turnId": "t",
        "itemId": id, "delta": text], nil)
      chat.flushText()
    }
    delta("a", 39)
    delta("b", 22)
    show()
    let id = "a/t/a/5"
    guard let top = feed.projectedOffset(for: id) else { preconditionFailure("missing piece") }
    feed.contentView.scroll(to: NSPoint(x: 0, y: top + 9))
    feed.reflectScrolledClipView(feed.contentView)
    precondition(feed.reading?.id == id)
    if !coalesced {
      let settings = ReadingPreferences.shared
      let original = settings.style
      let before = feed.reading!
      var large = original
      large.bodySize = 19
      large.density = .relaxed
      large.width = .narrow
      large.tracking = .loose
      settings.set(large)
      show(allowDeferred: true)
      precondition(feed.reading?.id == id && abs((feed.reading?.offset ?? .infinity) - before.offset) < 1)
      settings.set(original)
      show(allowDeferred: true)
      precondition(feed.reading?.id == id && abs((feed.reading?.offset ?? .infinity) - before.offset) < 1)
      print("PASS changing and restoring reading style while streaming preserves the reading anchor")
    }
    let initial = feed.renderedText(for: "t/b")
    let suffix = "|段落|\n\n|段落|"
    if coalesced { delta("b", 2) }
    chat.event("item/completed", ["threadId": "fixture", "turnId": "t",
      "item": ["type": "agentMessage", "id": "a", "text": "订正"]], nil)
    show()
    precondition(feed.earlierOutputUpdates == 1 && feed.reading?.id == "a/t/a/0")
    let previous = feed.renderedText(for: "t/b")
    precondition(previous.utf8.elementsEqual((coalesced ? initial + suffix : initial).utf8))
    delta("b", 2)
    show(allowDeferred: true)
    precondition(feed.reading?.id == "a/t/a/0")
    if feed.deferredThrough != nil { precondition(feed.renderedText(for: "t/b") == previous) }
    show(1)
    precondition(feed.renderedText(for: "t/b").utf8.elementsEqual((previous + suffix).utf8))
    precondition(feed.reading == nil && abs(feed.maximum - feed.y) < 1)
    print("PASS earlier deleted reading slice with a newer reply, append and explicit return, coalesced", coalesced)
  }

  @MainActor static func checkEarlierOutput() {
    checkEarlierReading(coalesced: false)
    checkEarlierReading(coalesced: true)
    let chat = Chat(.codex, Session(id: "fixture", title: "fixture", cwd: "/tmp"), "/tmp")
    chat.ready = true
    chat.running = true
    chat.activeTurn = "t"
    chat.lines = (0..<80).map { Line(id: "past/\($0)", kind: .agent, text: "历史 \($0)") }
    chat.lines.append(Line(id: "t/q", kind: .user, text: "问题"))
    let feed = FeedScroll(chat, saved: nil)
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: 650),
      styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = feed
    window.alphaValue = 0
    present(window)
    defer { window.orderOut(nil); chat.close() }
    func start(_ id: String) {
      chat.event("item/started", ["threadId": "fixture", "turnId": "t",
        "item": ["type": "commandExecution", "id": id, "command": "fixture", "status": "inProgress"]], nil)
    }
    func delta(_ id: String, _ text: String) {
      let method = id.hasPrefix("s") ? "item/commandExecution/outputDelta" : "item/agentMessage/delta"
      chat.event(method, ["threadId": "fixture", "turnId": "t", "itemId": id, "delta": text], nil)
    }
    func show(_ expected: Int, jump: Int = 0, phase: ReplyState = .working) {
      let state = Timeline(chat: chat, pending: nil, arriving: nil, phase: phase,
        jump: jump, footer: 88, follow: .constant(true))
      feed.update(state) { _ in }
      feed.layoutSubtreeIfNeeded()
      let ref = FeedScroll(chat, saved: nil)
      ref.update(state) { _ in }
      precondition(feed.matchesProjection(ref) && feed.earlierOutputUpdates == expected)
    }
    start("s0")
    start("s1")
    delta("progress", String(repeating: "进度🙂\r\n\r\n", count: 48))
    start("s2")
    delta("reply", "e")
    show(0)
    feed.contentView.scroll(to: NSPoint(x: 0, y: feed.maximum - 2300))
    feed.reflectScrolledClipView(feed.contentView)
    guard let mark = feed.reading else { preconditionFailure("reader expected") }
    feed.isHidden = true
    delta("s1", "\u{feff}第一条")
    chat.flushText()
    delta("s2", "第二条")
    delta("reply", "\u{301}")
    chat.flushText()
    feed.isHidden = false
    feed.resumeDisplay()
    show(1)
    precondition(feed.reading?.id == mark.id && abs((feed.reading?.offset ?? .infinity) - mark.offset) < 1)
    precondition(feed.renderedText(for: "t/reply").utf8.elementsEqual("e\u{301}".utf8))
    delta("s0", "补充\n")
    chat.flushText()
    show(2, jump: 1)
    precondition(feed.reading == nil && abs(feed.maximum - feed.y) < 1)
    chat.lines[0].text = "历史修订"
    delta("s1", "结束")
    chat.flushText()
    show(2, jump: 1)
    let prior = feed.insertedReplies
    feed.isHidden = true
    let more = String(repeating: "\r\n\r\n继续🙂", count: 18)
    delta("reply", more)
    chat.flushText()
    delta("s1", "前")
    chat.flushText()
    delta("new", "é")
    delta("s0", "后")
    chat.flushText()
    chat.event("item/completed", ["threadId": "fixture", "turnId": "t",
      "item": ["type": "agentMessage", "id": "new", "text": "e\u{301}"]], nil)
    feed.isHidden = false
    feed.resumeDisplay()
    show(2, jump: 1)
    precondition(feed.insertedReplies == prior + 1)
    precondition(feed.renderedText(for: "t/new").utf8.elementsEqual("e\u{301}".utf8))
    precondition(feed.renderedText(for: "t/reply").utf8.elementsEqual(("e\u{301}" + more).utf8))
    precondition(feed.reading == nil && abs(feed.maximum - feed.y) < 1)
    delta("reply", "补充🙂")
    chat.flushText()
    show(3, jump: 1)
    precondition(feed.renderedText(for: "t/reply").utf8.elementsEqual(("e\u{301}" + more + "补充🙂").utf8))
    chat.event("item/completed", ["threadId": "fixture", "turnId": "t",
      "item": ["type": "agentMessage", "id": "reply", "text": "a\u{340}"]], nil)
    show(4, jump: 1)
    precondition(feed.renderedText(for: "t/reply").utf8.elementsEqual("a\u{340}".utf8))
    precondition(feed.renderedText(for: "t/new").utf8.elementsEqual("e\u{301}".utf8))
    print("PASS earlier answer append and correction with newer answer already displayed")
    let revised = String(repeating: "说明🙂\r\n\r\n", count: 48)
    chat.event("item/started", ["threadId": "fixture", "turnId": "t",
      "item": ["type": "agentMessage", "id": "progress", "text": revised]], nil)
    show(5, jump: 1)
    precondition(feed.renderedText(for: "t/progress").utf8.elementsEqual(revised.utf8))
    func reslice(_ parts: Int, expected: Int) {
      // Distinguish the snapshots. A shorter unfinished prefix is a stale replay.
      let text = Array(repeating: "|\(parts)e\u{301}|", count: parts).joined(separator: "\n\n")
      chat.event("item/started", ["threadId": "fixture", "turnId": "t",
        "item": ["type": "agentMessage", "id": "progress", "text": text]], nil)
      show(expected, jump: 1)
      precondition(feed.renderedText(for: "t/progress").utf8.elementsEqual(text.utf8))
      precondition(feed.renderedText(for: "t/new").utf8.elementsEqual("e\u{301}".utf8))
    }
    reslice(4, expected: 6)
    reslice(2, expected: 7)
    reslice(65, expected: 7)
    reslice(3, expected: 7)
    chat.event("item/completed", ["threadId": "fixture", "turnId": "t",
      "item": ["type": "agentMessage", "id": "progress", "text": "进度已完成"]], nil)
    show(8, jump: 1)
    chat.event("item/completed", ["threadId": "fixture", "turnId": "t",
      "item": ["type": "agentMessage", "id": "progress", "text": revised]], nil)
    show(8, jump: 1)
    precondition(feed.renderedText(for: "t/progress") == "进度已完成")
    print("PASS stable, expanded and reduced pieces with fallback outside the bounded suffix")
    func complete(_ id: String, _ status: String, _ output: String) {
      chat.event("item/completed", ["threadId": "fixture", "turnId": "t",
        "item": ["type": "commandExecution", "id": id, "command": "fixture",
          "status": status, "aggregatedOutput": output]], nil)
    }
    complete("s0", "failed", "")
    show(9, jump: 1)
    precondition(chat.lines.first { $0.id == "t/s0" }?.text == "fixture\n")
    complete("s1", "declined", "a\u{340}")
    complete("s2", "completed", "a\u{300}")
    chat.event("turn/completed", ["threadId": "fixture",
      "turn": ["id": "t", "status": "completed", "durationMs": 65000] as JSON], nil)
    show(10, jump: 1, phase: .done)
    precondition(feed.reading == nil && abs(feed.maximum - feed.y) < 1)
    print("PASS earlier commands settling with a live sibling and then the completed turn")
    print("PASS first reply with live earlier command, correction and unseen prior slices")
    print("PASS earlier shell output, hidden mixed appends, reading, jump and intervening replacement")
  }

  @MainActor static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    checkTimes()
    checkReplyChanges()
    checkWorkBoundaries()
    checkInspectedWork()
    checkFirstReply()
    checkBatchedReply()
    checkReplyCorrection()
    checkEarlierOutput()
    let chat = Chat(.codex, Session(id: "demo", title: "demo", cwd: "/tmp"), "/tmp")
    chat.ready = true
    chat.opened = true
    chat.running = true
    chat.activeTurn = "t"
    chat.durations["t"] = 19
    let functional = ProcessInfo.processInfo.environment["TANDEM_CI_SUITE"] == "functional"
    chat.lines = (0..<(functional ? 48 : 1000)).map { Line(id: "old/\($0)", kind: .agent, text: "历史 \($0)") }
    chat.lines += [Line(id: "t/user", kind: .user, text: "请求"),
      Line(id: "t/agent", kind: .agent, text: "进度说明")]
    let state = Timeline(chat: chat, pending: nil, arriving: nil, phase: .working,
      jump: 0, footer: 86, follow: .constant(true))
    let feed = FeedScroll(chat, saved: nil)
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: 600),
      styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = feed
    window.alphaValue = 0
    present(window)
    feed.update(state) { _ in }
    func compare(_ fast: Bool, line: Int = #line) {
      let count = feed.toolUpdates
      feed.update(state) { _ in }
      precondition(feed.toolUpdates == count + (fast ? 1 : 0), "unexpected path at \(line)")
      let reference = FeedScroll(chat, saved: nil)
      reference.update(state) { _ in }
      precondition(feed.matchesProjection(reference), "different projection at \(line)")
    }
    func item(_ id: String, type: String = "commandExecution", final: Bool = false) {
      chat.event(final ? "item/completed" : "item/started", [
        "threadId": "demo", "turnId": "t",
        "item": ["id": id, "type": type, "command": "swift test",
          "status": final ? "completed" : "inProgress"]], nil)
    }
    func stdout(_ id: String) {
      chat.event("item/commandExecution/outputDelta", [
        "threadId": "demo", "turnId": "t", "itemId": id, "delta": "stdout\n"], nil)
    }
    chat.event("item/agentMessage/delta", [
      "threadId": "demo", "turnId": "t", "itemId": "agent",
      "delta": String(repeating: "正文\n\n", count: 100)], nil)
    chat.flushText()
    compare(false)
    precondition(feed.incrementalUpdates == 1)
    item("a")
    compare(true)
    item("b")
    item("plan", type: "plan")
    compare(true)
    var broad = 0, local = 0, output = 0
    let whole = chat.objectWillChange.sink { broad += 1 }
    let timeline = chat.transcript.objectWillChange.sink { local += 1 }
    let inspector = chat.commandOutput.objectWillChange.sink { output += 1 }
    defer { whole.cancel(); timeline.cancel(); inspector.cancel() }
    let rev = chat.revision
    stdout("a")
    stdout("b")
    chat.flushText()
    precondition(chat.revision == rev + 1)
    precondition(broad == 0 && local == 1 && output == 1)
    precondition(chat.lines.suffix(3).filter { $0.text.hasSuffix("stdout\n") }.count == 2)
    compare(true)
    item("b", final: true)
    precondition(broad > 0 && local == 2 && output == 1)
    compare(true)
    item("a", final: true)
    item("plan", type: "plan", final: true)
    compare(true)
    item("photo", type: "imageView", final: true)
    compare(true)
    chat.lines.insert(Line(id: "old/user", kind: .user, text: "历史"), at: 0)
    item("c")
    compare(false)
    chat.upsert(Line(id: "t/text", kind: .agent, text: "进度说明"))
    compare(false)
    let broadcasts = broad
    stdout("c")
    chat.flushText()
    precondition(broad > broadcasts && output == 1)
    compare(false)
    item("d")
    compare(true)
    broad = 0
    local = 0
    output = 0
    let batches = functional ? 3 : 100
    var costs = [Double]()
    for _ in 0..<batches {
      let start = functional ? nil : CACurrentMediaTime()
      stdout("d")
      chat.flushText()
      feed.update(state) { _ in }
      if let start { costs.append((CACurrentMediaTime() - start) * 1000) }
    }
    precondition(feed.toolUpdates == 7 + batches)
    precondition(broad == 0 && local == batches && output == batches)
    print("PASS command output notifications", broad, "whole chat,", local, "timeline,", output, "Activity")
    if !functional { print("PASS 100 tool batches p95", costs.sorted()[94], "ms") }
    item("d", final: true)
    compare(true)
    chat.activeTurn = "new"
    chat.upsert(Line(id: "new/tool", kind: .tool, text: "换轮"))
    compare(false)
    chat.activeTurn = "t"
    chat.upsert(Line(id: "t/newtext", kind: .agent, text: "继续"))
    compare(false)
    item("image", type: "imageGeneration", final: true)
    compare(false)
    chat.upsert(Line(id: "t/another", kind: .agent, text: "已生成图片"))
    compare(false)
    item("after-image")
    compare(false)
    chat.upsert(Line(id: "other/tool", kind: .tool, text: "跨轮"))
    compare(false)
    print("PASS incremental tool rendering matched full grouping, outputs, durations, badges and fallback")

    item("wait", type: "collabAgentToolCall")
    func checkWaiting(_ phase: ReplyState, live: Bool) {
      precondition(ReplyState.current(chat) == phase)
      let state = Timeline(chat: chat, pending: nil, arriving: nil, phase: phase,
        jump: 0, footer: 86, follow: .constant(true))
      feed.update(state) { _ in }
      feed.layoutSubtreeIfNeeded()
      precondition(feed.projectedLive("m/t/wait") == live)
      precondition((feed.projectedOffset(for: "phase") != nil) == (phase != .working))
    }
    checkWaiting(.working, live: true)
    chat.event("item/tool/requestUserInput", ["threadId": "demo", "turnId": "t", "isBlocking": true,
      "questions": [["id": "scope", "question": "复测范围？"]]], "ask")
    checkWaiting(.question, live: true)
    chat.event("item/commandExecution/requestApproval",
      ["threadId": "demo", "turnId": "t", "command": "swift test"], "approve")
    chat.event("serverRequest/resolved", ["threadId": "demo", "requestId": "ask"], nil)
    checkWaiting(.approval, live: true)
    chat.event("serverRequest/resolved", ["threadId": "demo", "requestId": "approve"], nil)
    checkWaiting(.working, live: true)
    chat.event("item/tool/requestUserInput", ["threadId": "demo", "turnId": "t", "isBlocking": true,
      "questions": [["id": "scope", "question": "复测范围？"]]], "next")
    item("wait", type: "collabAgentToolCall", final: true)
    checkWaiting(.question, live: false)
    print("PASS agent status and question or approval badges update independently")

    chat.event("serverRequest/resolved", ["threadId": "demo", "requestId": "next"], nil)
    item("mcp", type: "mcpToolCall")
    feed.update(state) { _ in }
    for message in ["第 1 步", "第 2 步", "第 2", ""] {
      chat.event("item/mcpToolCall/progress", ["threadId": "demo", "turnId": "t",
        "itemId": "mcp", "message": message], nil)
      feed.update(state) { _ in }
      let full = FeedScroll(chat, saved: nil)
      full.update(state) { _ in }
      precondition(feed.matchesProjection(full) && feed.projectedLive("m/t/mcp"))
    }
    item("mcp", type: "mcpToolCall", final: true)
    feed.update(state) { _ in }
    precondition(!feed.projectedLive("m/t/mcp"))
    print("PASS same-length, shortened and cleared MCP progress match a fresh projection")
  }
}
