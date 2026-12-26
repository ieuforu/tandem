import SwiftUI

// Compare the incremental timeline with a fresh projection of the same chat.
@main struct ToolStreamTest {
  @MainActor static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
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
    window.orderFront(nil)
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
  }
}
