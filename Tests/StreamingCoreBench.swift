import Foundation

// Same seed and 1,600 deltas as MotionTest. Exclude ingestion, layout and display.
@main struct StreamingCoreBench {
  static func main() {
    compareShortReplies()
    let seed = "正在回复。"
    let chunks = (0..<1600).map { "继续\($0)🙂 " }
    for batch in [8, 1600] {
      var prefix = seed
      let inputs = stride(from: 0, to: chunks.count, by: batch).map { i in
        prefix += chunks[i..<(i + batch)].joined()
        return prefix
      }
      measure("motion batch=\(batch)", seed, inputs, repeats: batch == 8 ? 10 : 200)
    }
    // Returning after a long scroll can deliver thousands of complete
    // source lines in one append. Include the fence scan, not only its tail.
    let code = "```swift\n" + String(repeating: "let x = a * b\n", count: 9000)
    print("Swift splitter only, 9000 source lines, no UI or text layout")
    measure("fence catch-up", "", [code], repeats: 100)
    let prose = String(repeating: "可以直接点开右上角的按钮展示更多细节……也可以按 ⌘K → 更多。\n", count: 1800)
    measure("punctuated CJK catch-up", "", [prose], repeats: 100)
    // The renderer looks for a closing marker on every live update. Exercise
    // that work separately from the incremental timeline splitter above.
    let script = "```js\n" + String(repeating: "let x = `a + b`;\n", count: 9000)
    var times = [Double]()
    for i in 0..<110 {
      let start = DispatchTime.now().uptimeNanoseconds
      let sections = ReplyFence.sections(script)
      let elapsed = DispatchTime.now().uptimeNanoseconds - start
      precondition(sections.count == 2 && sections[1].utf8.count == script.utf8.count - 3)
      if i >= 10 { times.append(Double(elapsed) / 1e3) }
    }
    times.sort()
    print("live JS fence n=100 sections p50/p95 µs", times[49], times[94])
    for (name, seed) in [
      ("short", String(repeating: "正文🙂", count: 30)),
      ("long line", String(repeating: "正文🙂", count: 13000)),
      ("long tail", "a\n\nb\n\nc\n\n" + String(repeating: "正文🙂", count: 13000)),
      ("open fence", "```swift\n" + String(repeating: "let a = 1\n", count: 13000)),
      ("paragraphs", String(repeating: "正文🙂\n\n", count: 11000))
    ] {
      let inputs = (1...80).map { seed + String(repeating: "x", count: $0) }
      measure(name, seed, inputs, repeats: 5)
    }
  }

  static func measure(_ name: String, _ seed: String, _ inputs: [String], repeats: Int) {
    var times = [Double]()
    for iteration in 0...repeats {
      var slices = ReplySlices()
      _ = slices.render(seed)
      for input in inputs {
        let start = DispatchTime.now().uptimeNanoseconds
        slices.appendVerified(input)
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        if iteration > 0 { times.append(Double(elapsed) / 1e3) }
      }
      precondition(slices.pieces.joined().utf8.elementsEqual(inputs.last!.utf8))
    }
    times.sort()
    let stats = [50, 95, 99].map { String(format: "%.3f", times[($0 * times.count - 1) / 100]) }
    print(name, "n=\(times.count) append p50/p95/p99 µs", stats.joined(separator: " / "))
  }

  // Alternate the original and optimized paths on the same fixture.
  // Exclude UI, row construction, and byte count validation from timing.
  @inline(never) static func run(_ cases: [(String, String)], _ fast: Bool) -> (Int, Int) {
    var slices = [String:ReplySlices]()
    var projected = [String]()
    for (id, text) in cases {
      if fast && StreamViewport.isSinglePlainPiece(text) {
        if !slices.isEmpty { slices[id] = nil }
        projected.append(text)
      } else {
        let pieces = slices[id, default: ReplySlices()].render(text)
        for (_, piece) in pieces.enumerated() { projected.append(piece) }
      }
    }
    return (slices.count, projected.reduce(0){ $0 + $1.utf8.count })
  }
  static func compareShortReplies() {
    let cases = (2000..<30000).map { ("past\($0)/reply", "历史 \($0)") }
    var timings = [[Double](), [Double]()]
    for round in 0..<44 {
      for which in [round % 2, 1 - (round % 2)] {
        let start = DispatchTime.now().uptimeNanoseconds
        let (count, bytes) = run(cases, which == 1)
        let nanoseconds = DispatchTime.now().uptimeNanoseconds - start
        precondition(count == (which == 1 ? 0 : 28000))
        precondition(bytes == cases.reduce(0) { $0 + $1.1.utf8.count })
        if round >= 4 { timings[which].append(Double(nanoseconds) / 1e6) }
      }
    }
    for (mode, times) in zip(["split + dictionary", "single-piece bypass"], timings) {
      let a = times.sorted()
      print(mode, "28000 short history replies, 40 trials, split and collect pieces p50/p95 ms", a[19], a[37])
    }
  }
}
