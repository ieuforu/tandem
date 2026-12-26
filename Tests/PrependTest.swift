import SwiftUI

@main @MainActor struct PrependTest {
  private static let functional = ProcessInfo.processInfo.environment["TANDEM_CI_SUITE"] == "functional"
  static func main() async throws {
    NSApplication.shared.setActivationPolicy(.prohibited)
    if functional {
      checkTurnIndexLifetime()
      checkPageIdentity()
      checkStreamingIndex()
      try await checkActivePages()
      checkToolPages()
      checkFirstReplyPages()
      // Exercise each projection once, including the cursor change on the last page.
      for fast in [false, true] { _ = try await exercise(incremental: fast) }
      _ = try await exercise(incremental: true, repliesOnly: true)
      return
    }
    // Alternate the order so neither implementation always runs cold.
    var results = [false: [Double](), true: [Double]()]
    for fast in [false, true, true, false, false, true] {
      let samples = try await exercise(incremental: fast)
      results[fast]!.append(contentsOf: samples)
    }
    for fast in [false, true] {
      let times = results[fast]!.sorted()
      print(fast ? "prepend" : "full", "n=\(times.count) median/max ms",
        String(format: "%.3f / %.3f", times[times.count / 2], times.last!))
    }
  }

  static func checkTurnIndexLifetime() {
    func snapshot(_ key: String, next: String) -> HistoryPage {
      let user: JSON = ["type": "userMessage", "id": "q",
        "content": [["type": "text", "text": key]]]
      let reply: JSON = ["type": "agentMessage", "id": "a", "text": "回答"]
      var page = HistoryPage([["id": key, "status": "completed", "items": [user, reply]]])
      page.next = next
      return page
    }
    let old = NSView(), current = NSView()
    defer { withExtendedLifetime((old, current)) {} }
    let chat = Chat(.codex, nil, "/tmp")
    let initial = snapshot("now", next: "A"), older = snapshot("prior", next: "B")
    precondition(chat.accept(initial) && chat.indexedTurnCount == 1)
    chat.setStreamingView(old)
    chat.clearStreamingView(old)
    precondition(chat.indexedTurnCount == nil)
    // A successful in-flight read still owns its rows and cursor after eviction.
    chat.prepend(older)
    precondition(chat.indexedTurnCount == nil && chat.earlier == "B" && chat.prependedCount == 2)
    let revision = chat.revision
    chat.prepend(older)
    precondition(chat.revision == revision && chat.lines.count == 4 && chat.indexedTurnCount == nil)
    chat.setStreamingView(current)
    chat.clearStreamingView(old)
    chat.prepend(snapshot("back", next: "C"))
    precondition(chat.indexedTurnCount == 3 && chat.lines.count == 6)
    chat.clearStreamingView(old)
    precondition(chat.indexedTurnCount == 3)
    chat.prepend(snapshot("start", next: ""))
    precondition(chat.indexedTurnCount == nil && chat.lines.count == 8 && chat.earlier.isEmpty)
    chat.close()

    let late = Chat(.codex, nil, "/tmp")
    late.setStreamingView(old)
    late.clearStreamingView(old)
    precondition(late.accept(initial) && late.indexedTurnCount == nil && late.earlier == "A")
    late.setStreamingView(current)
    late.prepend(older)
    precondition(late.indexedTurnCount == 2 && late.lines.count == 4)
    late.close()
    precondition(late.indexedTurnCount == nil)

    // The slash plus combining accent belongs to a single Character.
    // Matching "t/" by bytes alone would omit the second turn from the index.
    let split = Chat(.codex, nil, "/tmp")
    defer { split.close() }
    let marked = Line(id: "t/\u{301}/r", kind: .agent, text: "不同回合")
    split.lines = [Line(id: "t/q", kind: .user, text: "问题"), marked]
    split.prepend(older)
    precondition(split.indexedTurnCount == 3)
    var repeatPage = HistoryPage([])
    repeatPage.lines = [marked]
    repeatPage.next = "more"
    let lastRevision = split.revision, lastPrefix = split.prependedCount
    split.prepend(repeatPage)
    precondition(split.lines.count == 4 && split.earlier == "more")
    precondition(split.revision == lastRevision && split.prependedCount == lastPrefix)
    print("PASS prebind, unbind, delayed old and initial pages, rebind, last page and close")
  }

  static func checkPageIdentity() {
    let chat = Chat(.codex, nil, "/tmp")
    defer { chat.close() }
    func small(_ key: String) -> HistoryPage {
      var page = HistoryPage([["id": key, "status": "completed", "durationMs": 3000,
        "items": [
          ["type": "userMessage", "id": "q", "content": [["type": "text", "text": "问题"]]] as JSON,
          ["type": "agentMessage", "id": "a", "text": "回答"] as JSON,
        ]] as JSON])
      page.next = "older"
      return page
    }

    precondition(chat.accept(small("now")))
    chat.prepend(small("é"))
    precondition(chat.prependedCount == 2 && chat.lines.count == 4)
    let rev = chat.revision
    chat.prepend(small("e\u{301}"))
    precondition(chat.revision == rev && chat.lines.count == 4)
    var repeated = small("repeat")
    repeated.lines.append(repeated.lines[0])
    chat.prepend(repeated)
    precondition(chat.prependedCount == 0 && chat.lines.count == 6)
    var metadata = small("metadata")
    metadata.durations["now"] = 75
    chat.prepend(metadata)
    precondition(chat.prependedCount == 0 && chat.durations["now"] == 3)
    // Same count, but an intervening edit gave an old row a new identity.
    chat.lines[1].id = "renumbered/q"
    let count = chat.lines.count
    chat.prepend(small("renumbered"))
    precondition(chat.lines.count == count + 1 && chat.prependedCount == 0)
    precondition(chat.lines.filter { $0.id == "renumbered/q" }.count == 1)
    chat.lines.insert(Line(id: "generated/one", kind: .tool, text: ""), at: 1)
    chat.prepend(small("before"))
    chat.prepend(small("first"))
    precondition(chat.prependedCount == 0 && Set(chat.lines.map(\.id)).count == chat.lines.count)
    print("PASS page identity, canonical replay, duplicate filtering, duration, replacement and generated boundary")

    do {
      let chat = Chat(.codex, nil, "/tmp")
      defer { chat.close() }
      func answer(_ key: String) -> HistoryPage {
        var page = small(key)
        page.lines.removeAll { $0.kind != .agent }
        return page
      }
      precondition(chat.accept(answer("now")))
      chat.prepend(answer("old"))
      precondition(chat.prependedCount == 1 && chat.lines.count == 2)
      var unknown = answer("missing")
      unknown.results.removeAll()
      chat.prepend(unknown)
      precondition(chat.prependedCount == 0)
      chat.prepend(small("question"))
      precondition(chat.prependedCount == 0)
      print("PASS settled replies, missing result and older question boundary")
    }
  }

  static func page(_ range: Range<Int>, next: String) -> HistoryPage {
    var page = HistoryPage(range.map { i -> JSON in
      let text = """
        第 \(i) 段 **正文**

        \(String(repeating: "检查分段、滚动与锚点。\n\n", count: 16))
        | 项目 | 数量 |
        | --- | ---: |
        | 历史 | \(i) |

        ```swift
        let value = \(i)
        ```
        """
      let items: [JSON] = [
        ["type": "userMessage", "id": "q", "content": [["type": "text", "text": "问题 \(i)"]]],
        ["type": "commandExecution", "id": "a", "command": "pwd", "status": "completed"],
        ["type": "commandExecution", "id": "b", "command": "ls", "status": "completed"],
        ["type": "agentMessage", "id": "reply", "text": text],
      ]
      return ["id": "t\(i)", "durationMs": 3000, "status": "completed", "items": items]
    })
    page.next = next
    return page
  }

  static func checkStreamingIndex() {
    let chat = Chat(.codex, Session(id: "demo", title: "demo", cwd: "/tmp"), "/tmp")
    defer { chat.close() }
    let first = NSView(), second = NSView()
    defer { withExtendedLifetime((first, second)) {} }
    chat.setStreamingView(first)
    precondition(chat.accept(page(0..<8, next: "one")) && chat.indexedTurnCount == 8)
    chat.running = true
    func event(_ method: String, _ body: JSON) {
      var payload = body
      payload["threadId"] = "demo"
      payload["turnId"] = "live"
      chat.event(method, payload, nil)
    }
    event("item/started", ["item": ["type": "commandExecution", "id": "cmd",
      "command": "read", "status": "inProgress"] as JSON])
    event("item/agentMessage/delta", ["itemId": "reply", "delta": "答复"])
    event("item/commandExecution/outputDelta", ["itemId": "cmd", "delta": "结果"])
    event("item/agentMessage/delta", ["itemId": "reply", "delta": "🙂"])
    chat.flushText()
    precondition(chat.indexedTurnCount == 9 && chat.lines.last?.text == "答复🙂")
    let count = chat.lines.count
    var duplicate = HistoryPage([])
    duplicate.lines = [chat.lines.last!]
    duplicate.next = "two"
    chat.prepend(duplicate)
    precondition(chat.indexedTurnCount == 9 && chat.lines.count == count)
    event("item/completed", ["item": ["type": "agentMessage", "id": "reply", "text": "订正"] as JSON])
    precondition(chat.lines.last?.text == "订正" && chat.indexedTurnCount == 9)
    chat.clearStreamingView(first)
    chat.prepend(page(-1..<0, next: "three"))
    precondition(chat.indexedTurnCount == nil && chat.lines.count == count + 4)
    chat.setStreamingView(second)
    chat.clearStreamingView(first)
    chat.prepend(page(-2 ..< -1, next: "four"))
    precondition(chat.indexedTurnCount == 11 && chat.lines.count == count + 8)
    chat.lines[0].id = "renumbered/q"
    precondition(chat.indexedTurnCount == nil)
    chat.prepend(page(-3 ..< -2, next: ""))
    precondition(chat.earlier.isEmpty && chat.indexedTurnCount == nil)
    print("PASS active index through tool, mixed output, correction, duplicate, release and rebind")
  }

  static func checkActivePages() async throws {
    let root = CommandLine.arguments[1]
    let chat = Chat(.codex, Session(id: "demo", title: "demo", cwd: root), root)
    chat.ready = true
    chat.historyReady = true
    precondition(chat.accept(page(0..<20, next: "first")))
    chat.activeTurn = "live"
    chat.running = true
    chat.lines.append(Line(id: "live/reply", kind: .agent, text: "首段"))
    let host = FeedContainer(frame: NSRect(x: 0, y: 0, width: 840, height: 680))
    let feed = FeedScroll(chat, saved: nil)
    host.install(feed)
    let window = NSWindow(contentRect: host.bounds, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    window.alphaValue = 0
    window.orderFront(nil)
    defer { window.orderOut(nil); chat.close() }
    var jump = 0
    func commit() {
      let state = Timeline(chat: chat, pending: nil, arriving: nil, phase: .working,
        jump: jump, footer: 70, follow: .constant(true))
      feed.update(state) { _ in }
      host.layoutSubtreeIfNeeded()
      host.displayIfNeeded()
    }
    func append(_ text: String) {
      chat.event("item/agentMessage/delta",
        ["threadId": "demo", "turnId": "live", "itemId": "reply", "delta": text], nil)
      chat.flushText()
    }
    commit()
    try await Task.sleep(for: .milliseconds(180))
    feed.contentView.scroll(to: NSPoint(x: 0, y: feed.maximum * 0.55))
    feed.reflectScrolledClipView(feed.contentView)
    try await Task.sleep(for: .milliseconds(150))
    guard let anchor = feed.reading else { throw Issue("Missing live reader") }
    chat.loadingOlder = true
    append("🙂")
    commit()
    precondition(feed.deferredThrough == chat.revision)
    append("\n\n```swift\nlet x = 1")
    chat.prepend(page(-3..<0, next: "second"))
    chat.loadingOlder = false
    append("\n```\n\n末段")
    commit()
    precondition(feed.prependUpdates == 1 && feed.reading?.id == anchor.id)
    precondition(abs((feed.reading?.offset ?? .infinity) - anchor.offset) < 0.5)
    jump += 1
    commit()
    append("完成")
    commit()
    precondition(feed.reading == nil && abs(feed.maximum - feed.y) <= 0.5)
    precondition(feed.renderedText(for: "live/reply") == "首段🙂\n\n```swift\nlet x = 1\n```\n\n末段完成")
    chat.prepend(page(-4 ..< -3, next: ""))
    chat.lines[chat.lines.count - 1].text = "已订正"
    commit()
    precondition(feed.prependUpdates == 1 && feed.renderedText(for: "live/reply") == "已订正")
    let reference = FeedScroll(chat, saved: nil)
    reference.update(Timeline(chat: chat, pending: nil, arriving: nil, phase: .working,
      jump: jump, footer: 70, follow: .constant(true))) { _ in }
    precondition(feed.matchesProjection(reference))
    print("PASS live page with held and coalesced replies, bottom follow and correction")
  }

  static func checkToolPages() {
    let chat = Chat(.codex, Session(id: "demo", title: "demo", cwd: "/tmp"), "/tmp")
    defer { chat.close() }
    chat.ready = true
    chat.historyReady = true
    precondition(chat.accept(page(0..<24, next: "first")))
    chat.running = true
    func receive(_ method: String, _ item: JSON) {
      var payload = item
      payload["threadId"] = "demo"
      payload["turnId"] = "live"
      chat.event(method, payload, nil)
      chat.flushText()
    }
    receive("item/started", ["item": ["type": "userMessage", "id": "q",
      "content": [["type": "text", "text": "问题"]]] as JSON])
    let feed = FeedScroll(chat, saved: nil)
    func verify(_ updates: Int, phase: ReplyState = .working) {
      let state = Timeline(chat: chat, pending: nil, arriving: nil, phase: phase, jump: 0,
        footer: 72, follow: .constant(true))
      feed.update(state) { _ in }
      let reference = FeedScroll(chat, saved: nil)
      reference.update(state) { _ in }
      precondition(feed.prependUpdates == updates && feed.matchesProjection(reference))
    }
    verify(0)
    chat.prepend(page(-2..<0, next: "second"))
    verify(1)
    receive("item/started", ["item": ["id": "c", "type": "commandExecution",
      "command": "read", "status": "inProgress"] as JSON])
    verify(1)
    receive("item/commandExecution/outputDelta", ["itemId": "c", "delta": "上半"])
    chat.prepend(page(-3 ..< -2, next: "third"))
    receive("item/commandExecution/outputDelta", ["itemId": "c", "delta": "下半"])
    verify(2)
    chat.prepend(page(-4 ..< -3, next: "last"))
    receive("item/completed", ["item": ["id": "c", "type": "commandExecution",
      "command": "read", "aggregatedOutput": "订正", "status": "completed"] as JSON])
    verify(3)
    receive("item/agentMessage/delta", ["itemId": "r", "delta": "首段"])
    verify(3)
    chat.prepend(page(-5 ..< -4, next: ""))
    chat.lines[0].text = "修改之前的行"
    receive("item/agentMessage/delta", ["itemId": "r", "delta": "🙂"])
    verify(3)
    receive("turn/completed", ["turn": ["id": "live", "status": "completed", "durationMs": 65000] as JSON])
    verify(3, phase: .done)
    precondition(chat.durations["live"] == 65 && feed.renderedText(for: "live/r") == "首段🙂")
    print("PASS working prompt, tool pages, correction, reply, changed head and completion")
  }

  static func exercise(incremental: Bool, repliesOnly: Bool = false) async throws -> [Double] {
    let root = CommandLine.arguments[1]
    let chat = Chat(.codex, Session(id: "demo", title: "demo", cwd: root), root)
    let turns = functional ? 20 : 250
    let pages = functional ? 2 : 5
    func batch(_ range: Range<Int>, next: String) -> HistoryPage {
      var value = page(range, next: next)
      if repliesOnly { value.lines.removeAll { $0.kind != .agent } }
      return value
    }
    chat.accept(batch(0..<turns, next: "start"))
    let host = FeedContainer(frame: NSRect(x: 0, y: 0, width: 840, height: 680))
    let feed = FeedScroll(chat, saved: nil)
    host.install(feed)
    let window = NSWindow(contentRect: host.bounds, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.orderFront(nil)
    defer { window.orderOut(nil); chat.close() }
    let state = Timeline(chat: chat, pending: nil, arriving: nil, phase: .idle,
      jump: 0, footer: 70, follow: .constant(true))
    func commit() {
      feed.update(state) { _ in }
      host.layoutSubtreeIfNeeded()
      host.displayIfNeeded()
    }
    func scroll(_ y: CGFloat) {
      feed.contentView.scroll(to: NSPoint(x: 0, y: y))
      feed.reflectScrolledClipView(feed.contentView)
    }
    func verify(_ updates: Int, line: Int = #line) {
      precondition(feed.prependUpdates == updates, "unexpected path at \(line)")
      let reference = FeedScroll(chat, saved: nil)
      reference.update(state) { _ in }
      precondition(feed.matchesProjection(reference), "mismatched projection at \(line)")
    }

    host.layoutSubtreeIfNeeded()
    commit()
    try await Task.sleep(for: .milliseconds(300))
    scroll(feed.maximum * 0.45)
    try await Task.sleep(for: .milliseconds(300))
    guard let anchor = feed.reading else { throw Issue("No anchor") }
    let ids = Set(feed.visibleIDs)
    precondition(ids.contains(anchor.id))
    var drift: CGFloat = 0
    func checkViewport() {
      precondition(feed.stamp == chat.revision && Set(feed.visibleIDs) == ids)
      precondition(feed.reading?.id == anchor.id)
      drift = max(drift, abs(feed.reading!.offset - anchor.offset))
      precondition(drift <= 0.5)
    }

    // Time only the mutation, synchronous projection, layout and display calls.
    // The fresh full projection for correctness runs outside the timer.
    var samples = [Double]()
    for i in 1...pages {
      let start = -5 * i
      let added = batch(start..<(start + 5), next: i == pages ? "" : "p\(i)")
      chat.loadingOlder = true
      commit()
      checkViewport()
      let t = functional ? nil : CACurrentMediaTime()
      if incremental {
        chat.prepend(added)
      } else {
        var existing = Set(chat.lines.map(\.id))
        let prefix = added.lines.filter { existing.insert($0.id).inserted }
        chat.durations.merge(added.durations) { old, _ in old }
        chat.earlier = added.next
        chat.lines.insert(contentsOf: prefix, at: 0)
      }
      chat.loadingOlder = false
      commit()
      if let t { samples.append((CACurrentMediaTime() - t) * 1000) }
      checkViewport()
      let items = repliesOnly ? 1 : 4
      precondition(chat.lines.count == (turns + 5 * i) * items && chat.earlier == added.next)
      let first = repliesOnly ? "reply" : "q"
      precondition(chat.lines.first?.id == "t\(start)/\(first)" && chat.durations["t\(start)"] == 3)
      verify(incremental ? i : 0)
      try await Task.sleep(for: .milliseconds(100))
      checkViewport()
    }
    scroll(feed.maximum)
    try await Task.sleep(for: .milliseconds(150))
    chat.lines.append(Line(id: "end/live", kind: .agent, text: "最新消息"))
    commit()
    precondition(feed.reading == nil && abs(feed.maximum - feed.y) <= 0.5)
    precondition(feed.visibleIDs.contains("a/end/live/0"))
    if functional {
      print("PASS", incremental ? "prepend" : "full", "projection, viewport, bottom follow")
    } else {
      print(incremental ? "prepend" : "full", "5 x 20 rows, median/max ms", samples.sorted()[2],
        samples.max()!, "max drift pt", drift, "PASS projection, viewport, bottom follow")
    }
    guard incremental && !repliesOnly else { return samples }

    // A partial first turn can change the association between a question and its answer.
    chat.lines.removeFirst()
    chat.earlier = "older"
    commit()
    let prior = -5 * pages - 1
    chat.prepend(page(prior..<(prior + 1), next: "older2"))
    commit()
    verify(pages)
    // Replayed items are dropped; unseen items in a shared turn require regrouping.
    var overlap = page(prior..<(prior + 1), next: "older3")
    overlap.lines.insert(Line(id: "t\(prior)/new", kind: .user, text: "补充"), at: 0)
    let count = chat.lines.count
    chat.prepend(overlap)
    commit()
    verify(pages)
    precondition(chat.lines.count == count + 1 && chat.lines.first?.id == "t\(prior)/new")
    chat.lines[chat.lines.count - 1].text = "并发修正"
    chat.prepend(page((prior - 1)..<prior, next: ""))
    commit()
    verify(pages)
    precondition(feed.renderedText(for: "end/live") == "并发修正")
    print("PASS fallback for partial first turn, shared turn, duplicate IDs and intervening edit")

    // A generated image in the last new turn must precede the old question.
    chat.earlier = "images"
    commit()
    chat.prepend(HistoryPage([["id": "assets", "items": [
      ["type": "userMessage", "id": "prompt", "content": []] as JSON,
      ["type": "imageGeneration", "id": "img", "status": "completed"] as JSON,
      ["type": "agentMessage", "id": "caption", "text": "示例"] as JSON,
    ]]]))
    commit()
    verify(pages + 1)
    return samples
  }

  static func checkFirstReplyPages() {
    for order in ["first", "page", "done"] {
      for action in ["ongoing", "finish", "correction", "head", "two", "image"] {
        let chat = Chat(.codex, Session(id: "demo", title: "demo", cwd: "/tmp"), "/tmp")
        defer { chat.close() }
        chat.ready = true
        chat.historyReady = true
        precondition(chat.accept(page(0..<16, next: "more")))
        chat.running = true
        func receive(_ method: String, _ item: JSON) {
          var payload = item
          payload["threadId"] = "demo"
          payload["turnId"] = "live"
          chat.event(method, payload, nil)
          chat.flushText()
        }
        func append(_ text: String) {
          receive("item/agentMessage/delta", ["itemId": "r", "delta": text])
        }
        func finish() {
          receive("turn/completed", ["turn": ["id": "live", "status": "completed", "durationMs": 65000] as JSON])
        }
        receive("item/started", ["item": ["type": "userMessage", "id": "q",
          "content": [["type": "text", "text": "问题"]]] as JSON])
        receive("item/started", ["item": ["type": "commandExecution", "id": "cmd",
          "command": "read", "status": "inProgress"] as JSON])
        let feed = FeedScroll(chat, saved: nil)
        func verify(_ expected: Int) {
          let phase: ReplyState = chat.running ? .working : .done
          let state = Timeline(chat: chat, pending: nil, arriving: nil, phase: phase, jump: 0,
            footer: 72, follow: .constant(true))
          feed.update(state) { _ in }
          let reference = FeedScroll(chat, saved: nil)
          reference.update(state) { _ in }
          precondition(feed.prependUpdates == expected && feed.matchesProjection(reference))
        }
        verify(0)
        receive("item/completed", ["item": ["type": "commandExecution", "id": "cmd",
          "command": "read", "aggregatedOutput": "结果", "status": "completed"] as JSON])
        if action == "image" {
          receive("item/completed", ["item": ["type": "imageGeneration", "id": "picture",
            "status": "completed", "result": "AQID"] as JSON])
        }
        if order == "page" { chat.prepend(page(-2..<0, next: "next")) }
        append("é")
        if action == "correction" {
          receive("item/completed", ["item": ["type": "agentMessage", "id": "r", "text": "e\u{301}"] as JSON])
        }
        if order == "done" { finish() }
        if order != "page" { chat.prepend(page(-2..<0, next: "next")) }
        if action == "finish", chat.running { finish() }
        if action == "two" { chat.prepend(page(-3 ..< -2, next: "")) }
        if action == "head" { chat.lines[8].text = "另一条消息" }
        let updates = ["two", "head", "image"].contains(action) ? 0 : 1
        verify(updates)
        var answer = action == "correction" ? "e\u{301}" : "é"
        if chat.running {
          if action != "correction" { append("🙂"); answer += "🙂" }
          finish()
          verify(updates)
        }
        precondition(chat.durations["live"] == 65)
        precondition(feed.renderedText(for: "live/r").utf8.elementsEqual(answer.utf8))
      }
    }
    print("PASS 18 first-answer pages, completion before paint, command, bytes and fallback")
  }
}
