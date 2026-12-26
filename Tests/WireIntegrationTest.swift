import Foundation

// Drive the production pipe reader without launching a CLI or contacting an account.
@main @MainActor struct WireIntegrationTest {
  static func main() async throws {
    let suite = ProcessInfo.processInfo.environment["TANDEM_CI_SUITE"]
    if suite != "performance" { try await checkOrder() }
    if suite != "functional" { try await compare() }
  }

  static func checkOrder() async throws {
    let methods = ["item/agentMessage/delta", "item/commandExecution/outputDelta", "item/plan/delta"]
    var wire = Data(), expected = [Data]()
    func canonical(_ packet: JSON) -> Data {
      try! JSONSerialization.data(withJSONObject: packet, options: [.sortedKeys, .withoutEscapingSlashes])
    }
    func emit(_ method: String, _ params: JSON, id: Any? = nil) {
      var event: JSON = ["method": method, "params": params]
      event["id"] = id
      expected.append(canonical(event))
      if expected.count.isMultiple(of: 2) { event["jsonrpc"] = "2.0" }
      wire.append(canonical(event))
      wire.append(contentsOf: [13, 10])
    }
    func delta(_ i: Int, _ text: String) -> JSON {
      ["threadId": "会话\(i % 2)", "turnId": "turn\(i % 2)", "itemId": "item\(i % 3)", "delta": text]
    }
    emit(methods[0], delta(0, "first"))
    wire.append(contentsOf: #"{"id":1,"result":{"data":[{"id":"new"},{"id":"old"}],"nextCursor":"more"}}"#.utf8)
    wire.append(10)
    emit(methods[1], delta(1, "🐈\n\u{0}中文\t\"\\"))
    let split = wire.range(of: Data("🐈".utf8))!.lowerBound + 2
    for i in 0..<120 {
      emit(methods[i % 3], delta(i, "\(i)待续"))
      if i == 60 {
        emit("item/commandExecution/requestApproval", ["command": "fixture"], id: "approve")
        emit(methods[0], delta(0, "request"), id: 42)
        emit(methods[1], delta(1, "null"), id: NSNull())
        var extended = delta(2, "extra")
        extended["future"] = ["preserve": true]
        emit(methods[2], extended)
        wire.append(contentsOf: "\n{broken\n[]\n".utf8)
        emit("session/update", ["update": ["sessionUpdate": "agent_message_chunk"]])
      }
    }
    emit(methods[2], delta(2, String(repeating: "长", count: 30_000)))
    emit(methods[0], delta(0, "last"))
    emit("turn/completed", ["turn": ["id": "turn0", "status": "completed"]])
    wire.append(contentsOf: #"{"method":"unterminated"}"#.utf8)

    for (engine, rust) in [(Engine.codex, false), (.codex, true), (.agy, true)] {
      let rpc = RPC(), pipe = Pipe(), output = pipe.fileHandleForWriting
      var received = [Data](), lost = false
      rpc.onEvent = { method, params, id in
        var event: JSON = ["method": method, "params": params]
        event["id"] = id
        received.append(canonical(event))
      }
      rpc.onLoss = { _ in lost = true }
      rpc.startReading(pipe.fileHandleForReading, engine: engine, useRust: rust)
      // Only release the second half of the emoji after the synthetic page reply
      // has crossed the pipe. The request goes to RPC's unconnected in-memory pipe.
      let prefix = wire[..<split], suffix = wire[split...]
      let first = Task { @MainActor in try output.write(contentsOf: prefix) }
      let result = try await rpc.call("thread/turns/list", [:], timeout: 5)
      try await first.value
      let page = result["page"] as? HistoryPage
      precondition(page?.turnIDs == ["old", "new"] && page?.next == "more")
      precondition(received == [expected[0]])
      let writer = Task.detached {
        try output.write(contentsOf: suffix)
        try output.close()
      }
      for _ in 0..<500 where !lost { try await Task.sleep(for: .milliseconds(10)) }
      precondition(lost && received == expected, "\(engine) rust=\(rust) received \(received.count) events")
      try await writer.value
      print("PASS \(engine) rust=\(rust) \(received.count) ordered events, split UTF-8, approval, history and EOF")
    }
  }

  // One write per sample, one marker to end it. Time through the actual Chat
  // accumulator, including MainActor scheduling but excluding display/layout.
  static func compare() async throws {
    for count in [1, 32] {
      var samples = [false: [Double](), true: [Double]()]
      for rust in [false, true, true, false] {
        samples[rust]!.append(contentsOf: try await replay(count, rust: rust))
      }
      for rust in [false, true] {
        let times = samples[rust]!.sorted()
        print("pipe -> Chat", count, "deltas rust=\(rust) n=\(times.count) p50/p95 ms",
          String(format: "%.4f / %.4f", times[times.count / 2], times[times.count * 95 / 100 - 1]))
      }
    }
  }

  static func replay(_ count: Int, rust: Bool) async throws -> [Double] {
    let pipe = Pipe()
    let chat = Chat(.codex, Session(id: "thread", title: "fixture", cwd: "/tmp"), "/tmp")
    chat.running = true
    let rpc = chat.rpc
    let event = rpc.onEvent!, direct = rpc.onDelta!
    var hit = 0
    rpc.onDelta = { delta in
      hit += 1
      direct(delta)
    }
    let (markers, notify) = AsyncStream<UInt64>.makeStream()
    var reader = markers.makeAsyncIterator()
    rpc.onEvent = { method, params, id in
      if method == "fixture/end" {
        chat.flushText()
        notify.yield(DispatchTime.now().uptimeNanoseconds)
      } else { event(method, params, id) }
    }
    rpc.onLoss = { _ in notify.finish() }
    rpc.startReading(pipe.fileHandleForReading, engine: .codex, useRust: rust)
    defer {
      try? pipe.fileHandleForWriting.close()
      chat.close()
    }
    let chunk = #"{"method":"item/agentMessage/delta","params":{"threadId":"thread","turnId":"turn","itemId":"item","delta":"流🙂"}}"# + "\n"
    let marker = #"{"method":"fixture/end"}"# + "\n"
    let input = Data((String(repeating: chunk, count: count) + marker).utf8)
    let watchdog = Task {
      try await Task.sleep(for: .seconds(10))
      notify.finish()
    }
    defer { watchdog.cancel() }
    var times = [Double]()
    for i in 0..<220 {
      let t = DispatchTime.now().uptimeNanoseconds
      try pipe.fileHandleForWriting.write(contentsOf: input)
      guard let end = await reader.next() else { throw Issue("missing batch marker") }
      if i >= 20 { times.append(Double(end - t) / 1e6) }
    }
    precondition(chat.activeTurn == "turn" && chat.lines.count == 1 && chat.lines[0].id == "turn/item")
    precondition(chat.lines[0].text == String(repeating: "流🙂", count: 220 * count))
    precondition(hit == (rust ? count * 220 : 0), "unexpected Rust fallback")

    // Delayed events from another conversation, turn and a finalized item
    // must not leak into the answer. The authoritative correction wins.
    let correction = #"{"method":"item/completed","params":{"threadId":"thread","turnId":"turn","item":{"type":"agentMessage","id":"item","text":"final"}}}"# + "\n"
    let wrongThread = chunk.replacingOccurrences(of: #""thread""#, with: #""elsewhere""#)
      .replacingOccurrences(of: #""item""#, with: #""unexpected""#)
    let wrongTurn = chunk.replacingOccurrences(of: #""turn""#, with: #""stale""#)
    let done = #"{"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"turn","status":"completed"}}}"# + "\n"
    let tail = wrongThread + wrongTurn + correction + chunk + done + chunk + marker
    try pipe.fileHandleForWriting.write(contentsOf: Data(tail.utf8))
    guard await reader.next() != nil else { throw Issue("missing correction marker") }
    precondition(!chat.running && chat.lines.count == 1 && chat.lines[0].text == "final")
    return times
  }
}
