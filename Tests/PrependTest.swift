import SwiftUI

@main @MainActor struct PrependTest {
  private static let functional = ProcessInfo.processInfo.environment["TANDEM_CI_SUITE"] == "functional"
  static func main() async throws {
    NSApplication.shared.setActivationPolicy(.prohibited)
    if functional {
      // Exercise each projection once, including the cursor change on the last page.
      for fast in [false, true] { _ = try await exercise(incremental: fast) }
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

  static func exercise(incremental: Bool) async throws -> [Double] {
    let root = CommandLine.arguments[1]
    let chat = Chat(.codex, Session(id: "demo", title: "demo", cwd: root), root)
    let turns = functional ? 20 : 250
    let pages = functional ? 2 : 5
    chat.accept(page(0..<turns, next: "start"))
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
      let added = page(start..<(start + 5), next: i == pages ? "" : "p\(i)")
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
      precondition(chat.lines.count == turns * 4 + 20 * i && chat.earlier == added.next)
      precondition(chat.lines.first?.id == "t\(start)/q" && chat.durations["t\(start)"] == 3)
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
    guard incremental else { return samples }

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
}
