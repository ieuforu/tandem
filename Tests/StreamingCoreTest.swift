import Foundation

// No AppKit, account or server. Exercise the same slices used for live rows and history.
@main struct StreamingCoreTest {
  static func main() {
    let head = String(repeating: "a", count: 481) + "\n\nb\n\nc\n\n"
    var slices = ReplySlices()
    _ = slices.render(head + "x")
    slices.appendVerified(head + "x\n\ny\n\nz\n\nw")
    precondition(slices.pieces == [head, "x\n\ny\n\nz\n\n", "w"])
    precondition(slices.render("修正\r") == ["修正\r"])
    precondition(slices.render("修正\r\n正文") == ["修正\r\n正文"])
    precondition(slices.render("") == [""])

    for nl in ["\n", "\r", "\r\n", "\u{B}", "\u{C}", "\u{85}", "\u{2028}", "\u{2029}"] {
      let intro = "中文©…👩🏽‍💻e\u{301}" + nl + nl
      let table = ["|A|B|", "|---|---|", "|1|2|", "", ""].joined(separator: nl)
      let code = ["```swift", "let x = 1", "", "print(x)", "```", "", ""].joined(separator: nl)
      check([intro, table, code, "结束"])
    }
    check(["foo\n\n", "|\u{301}foo|"])
    check(["```swift\n" + String(repeating: "长🙂", count: 100) + "\n```\r\n", "done"])
    check([String(repeating: "无换行🙂", count: 100)])
    let intro = "说明\n\n", end = "结束"
    let embedded = "swift\nlet x = \"```\"\n\n\n\nprint(x)\n"
    let nested = "markdown\r\n```swift\r\n\r\n\r\nprint(1)\r\n```\r\n"
    for (ticks, source) in [("```", embedded), ("````", nested)] {
      let block = ticks + source + ticks + "\n"
      check([intro, block, end])
      precondition(ReplyFence.sections(intro + block + end) == [intro, source, "\n" + end])
      let open = intro + ticks + source
      precondition(ReplyFence.sections(open) == [intro, source])
    }
    for sample in ["内联 ```abc```", "    ```swift", "\u{0600}```", "\\```", "```bad`info"] {
      precondition(ReplyFence.sections(sample) == [sample])
    }
    precondition(ReplyFence.sections("  ```swift\nx\n ````  \t\n") == ["", "swift\nx\n", "\n"])
    // Search windows may straddle a multi-byte scalar, a pair of ticks
    // or the first byte of the real delimiter. None can shift the boundary.
    for pad in 0..<12 {
      let prose = "中文🙂" + String(repeating: "x", count: pad) + " `x` ``y``\n"
      let body = "js\n" + String(repeating: "let x = `a + b`;\n", count: 500)
      let open = prose + "```" + body
      precondition(ReplyFence.sections(open) == [prose, body])
      precondition(ReplyFence.sections(open + "```\nOK") == [prose, body, "\nOK"])
    }
    print("PASS literal backticks, indented fences, longer closing runs and nested examples")
    print("PASS short tail, correction, split Unicode, CRLF, tables and fences")

    var range = TextAppendRange()
    range.record(revision: 1, appending: "a")
    range.record(revision: 2, appending: "a")
    precondition(range.accepts("a", since: 0))
    range.record(revision: 3, appending: nil)
    range.record(revision: 4, appending: "a")
    precondition(!range.accepts("a", since: 2) && range.accepts("a", since: 3))
    range.record(revision: 5, appending: "b")
    precondition(!range.accepts("a", since: 4) && !range.accepts("b", since: 3))
    precondition(StreamViewport.shouldDefer(distanceBelow: 81, following: false, deferred: true))
    precondition(!StreamViewport.shouldDefer(distanceBelow: 80, following: false, deferred: true))
    precondition(!StreamViewport.shouldDefer(distanceBelow: 160, following: false, deferred: false))
    precondition(!StreamViewport.shouldDefer(distanceBelow: 999, following: true, deferred: true))
    print("PASS revision barriers and viewport thresholds")

    var momentum = ReturnMomentum()
    precondition(!momentum.consume(.momentum, at: 0))
    momentum.jump(at: 1)
    precondition(!momentum.consume(.lifted, at: 1.01))
    for i in 1...60 {
      precondition(momentum.consume(.momentum, at: 1.01 + Double(i) / 60))
    }
    precondition(momentum.consume(.momentumEnded, at: 2.02) && !momentum.active)
    momentum.jump(at: 3)
    precondition(!momentum.consume(.direct, at: 3.01))
    precondition(!momentum.consume(.momentum, at: 3.02))
    momentum.jump(at: 4)
    precondition(!momentum.consume(.momentum, at: 5) && !momentum.active)
    print("PASS return across finger lift, continuous inertia, new input and missing end")

    #if TANDEM_RUST
      checkWire()
    #endif
  }

  static func check(_ expected: [String]) {
    let input = expected.joined()
    var live = ReplySlices(), prefix = ""
    for scalar in input.unicodeScalars {
      let frozen = live.pieces.dropLast()
      prefix.unicodeScalars.append(scalar)
      live.appendVerified(prefix)
      precondition(live.pieces.joined().utf8.elementsEqual(prefix.utf8))
      precondition(live.pieces.starts(with: frozen))
      var history = ReplySlices()
      precondition(live.pieces == history.render(prefix), "batch-dependent split at \(prefix.debugDescription)")
    }
    precondition(live.pieces == expected, "wrong slices: \(live.pieces)")
  }

  #if TANDEM_RUST
    static func checkWire() {
      var wire = CodexWire()
      let event = #"{"method":"item/agentMessage/delta","params":{"threadId":"demo","turnId":"t","itemId":"live","delta":"继续🙂\n"}}"# + "\n"
      let marker = #"{"method":"turn/completed"}"#
      let data = Data(("skip" + String(repeating: event, count: 65) + marker + "\n" + event).utf8).dropFirst(4)
      guard let result = wire.decode(data), result.count == 4,
        case .deltas(let first) = result[0], case .deltas(let second) = result[1],
        case .original(let range) = result[2], case .deltas(let last) = result[3]
      else { preconditionFailure("lost batch or fallback boundary") }
      precondition(first.count == 64 && second.count == 1 && last.count == 1)
      precondition(data[range].elementsEqual(marker.utf8))
      precondition((first + second + last).allSatisfy {
        $0.threadID == "demo" && $0.turnID == "t" && $0.itemID == "live" && $0.text == "继续🙂\n"
      })
      precondition(wire.decode(data.dropLast()) == nil)
      print("PASS Swift/Rust batch boundary, fallback, nonzero Data index and incomplete input")
    }
  #endif
}
