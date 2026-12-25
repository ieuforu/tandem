import Foundation

@main struct EdgeBench {
  @MainActor static func main() {
    func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
    func stats(_ arr: [Double]) -> String {
      let a = arr.sorted()
      return [a[a.count / 2], a[Int(ceil(Double(a.count) * 0.95)) - 1], a.last!].map {
        String(format: "%.4f", $0)
      }.joined(separator: " ")
    }
    for count in [300, 3000, 30000] {
      for lanes in [1, 8] {
        let chat = Chat(.codex, Session(id: "demo", title: "demo", cwd: "/tmp"), "/tmp")
        chat.ready = true
        chat.opened = true
        chat.running = true
        chat.activeTurn = "t"
        var lines = (0..<count).map { Line(id: "old/\($0)", kind: .agent, text: "历史") }
        // Same eight tools in each case. Only the destinations of the deltas vary.
        for i in 0..<8 { lines.append(Line(id: "t/\(i)", kind: .tool, text: "")) }
        chat.lines = lines
        lines = []
        let events: [JSON] = (0..<8).map {
          ["threadId": "demo", "turnId": "t", "itemId": "\($0)", "delta": "x"]
        }
        var times = [Double]()
        for k in 0..<65 {
          let start = now()
          for j in 0..<32 {
            chat.event("item/commandExecution/outputDelta", events[7 - j % lanes], nil)
          }
          chat.flushText()
          let t = now() - start
          if k >= 5 { times.append(t) }
        }
        precondition(chat.lines.suffix(8).reduce(0) { $0 + $1.text.count } == 65 * 32)
        print(
          "event+flush, history", count, "lanes", lanes, "32 events/batch p50 p95 max ms",
          stats(times))
      }
    }
    for kb in [8, 32, 128] {
      for fenced in [false, true] {
        var pieces = ReplySlices()
        let s = fenced ? "let sum = number + 1\n" : "这是第一行，测试普通文本。\n\n"
        var body =
          (fenced ? "```swift\n" : "") + String(repeating: s, count: kb * 1024 / s.utf8.count)
        _ = pieces.render(body)
        var times = [Double]()
        for k in 0..<65 {
          body.append("a")
          let start = now()
          pieces.appendVerified(body)
          let t = now() - start
          if k >= 5 { times.append(t) }
        }
        precondition(pieces.pieces.joined() == body)
        print(
          "ReplySlices", kb, "KiB", fenced ? "open code" : "paragraphs", "append p50 p95 max ms",
          stats(times))
      }
    }
  }
}
