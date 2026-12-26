import Foundation

// Drive the production pipe reader without launching a CLI or contacting an account.
@main @MainActor struct WireIntegrationTest {
  static func main() async throws {
    if CommandLine.arguments.dropFirst().elementsEqual(["--aggregate"]) {
      try await checkCommandStorage()
      return
    }
    if CommandLine.arguments.dropFirst().elementsEqual(["--coalesced"]) {
      try await checkCoalescing()
      return
    }
    if CommandLine.arguments.dropFirst().elementsEqual(["--storage"]) {
      try await checkStorage()
      return
    }
    let suite = ProcessInfo.processInfo.environment["TANDEM_CI_SUITE"]
    if suite != "performance" {
      try await checkOrder()
      try await checkCommandOutput()
      try await checkReadBoundaries()
      try await checkMarkers()
      try checkSparseFields()
    }
    if suite != "functional" { try await compare() }
  }

  // Both readers must deliver the same source bytes as a full replay.
  // Each history reply fences one pipe write, splitting a field's BOM.
  static func checkMarkers() async throws {
    let mark = "\u{feff}", thread = mark + "thread", turn = mark + "turn", item = mark + "item"
    for encoded in [mark, "\\uFEFF", "\\uFeFf", "\\ufeff"] {
      // The transport signature and any actual spaces are independent
      // of the first scalar in the field. A literal "\\uFEFF" stays literal.
      for pad in 0..<32 {
        let raw = #"{"delta":"\#(encoded)","tail":" \#(encoded)\n\#(encoded)","literal":"\\uFEFF"}"#
        let prefix = String(repeating: " ", count: pad)
        let input = Data((mark + prefix + raw).utf8)
        guard let packet = WireJSON.object(input) else { preconditionFailure("missing packet") }
        precondition(packet.str("delta").utf8.elementsEqual(mark.utf8))
        precondition(packet.str("tail").utf8.elementsEqual((" " + mark + "\n" + mark).utf8))
        precondition(packet.str("literal") == "\\uFEFF")
      }
    }
    var invalid = Data(("{\"delta\":\"" + mark).utf8)
    invalid.append(0xff)
    invalid.append(contentsOf: "\"}".utf8)
    precondition(WireJSON.object(invalid) == nil)
    precondition(WireJSON.object(Data(#"{"delta":"\uFEFF\q"}"#.utf8)) == nil)
    let pieces = [mark, mark + "A", mark + mark, "中" + mark + "文", " \n" + mark,
      "\\uFEFF", "\\" + mark, "\"" + mark, " " + mark, mark + "\u{301}🙂"]
    func json(_ value: JSON, escaped: Bool) throws -> Data {
      let raw = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
      guard escaped else { return raw }
      return Data(String(decoding: raw, as: UTF8.self)
        .replacingOccurrences(of: mark, with: "\\uFeFf", options: .literal).utf8)
    }
    for rust in [false, true] {
      let pipe = Pipe(), output = pipe.fileHandleForWriting
      let chat = Chat(.codex, Session(id: thread, title: "fixture", cwd: "/tmp"), "/tmp")
      chat.running = true
      let rpc = chat.rpc, direct = rpc.onDelta!
      var hits = 0, joined = ""
      rpc.onDelta = { delta in hits += 1; direct(delta) }
      rpc.onLoss = nil
      rpc.startReading(pipe.fileHandleForReading, engine: .codex, useRust: rust)
      defer { try? output.close(); chat.close() }
      for pass in 0..<2 {
        var block = Data()
        for text in pieces {
          joined += text
          let params: JSON = ["threadId": thread, "turnId": turn, "itemId": item, "delta": text]
          block.append(try json(["method": "item/agentMessage/delta", "params": params], escaped: pass == 1))
          block.append(10)
        }
        let first: JSON = ["id": 2 * pass + 1, "result": ["data": [JSON]()]]
        var prefix = try json(first, escaped: false)
        prefix.append(10)
        let split = block.range(of: Data((pass == 0 ? mark : "\\uFeFf").utf8))!.lowerBound + pass + 1
        prefix.append(block[..<split])
        let write = Task { @MainActor [prefix] in try output.write(contentsOf: prefix) }
        _ = try await HistoryPage.read(rpc, id: thread)
        try await write.value
        let row: JSON = ["id": item, "type": "agentMessage", "text": joined]
        let page: JSON = ["data": [["id": turn, "status": "completed", "items": [row]] as JSON],
          "nextCursor": mark + "more"]
        var suffix = Data(block[split...])
        suffix.append(try json(["id": 2 * pass + 2, "result": page], escaped: pass == 1))
        suffix.append(10)
        let finish = Task { @MainActor [suffix] in try output.write(contentsOf: suffix) }
        let history = try await HistoryPage.read(rpc, id: thread)
        try await finish.value
        chat.flushText()
        precondition(chat.lines.count == 1 && history.lines.count == 1)
        precondition(history.next.utf8.elementsEqual((mark + "more").utf8))
        precondition(chat.lines[0].id.utf8.elementsEqual((turn + "/" + item).utf8))
        precondition(chat.lines[0].text.utf8.elementsEqual(joined.utf8))
        precondition(history.lines[0].text.utf8.elementsEqual(joined.utf8))
        precondition(hits == (rust ? (pass + 1) * pieces.count : 0))
      }
      // Keep the transport usable after rejecting an invalid history
      // cursor. A null cursor on the subsequent reply is a valid last page.
      for id in 5...6 {
        var page: JSON = ["data": [JSON]()]
        if id == 5 { page["nextCursor"] = 42 }
        else { page["nextCursor"] = NSNull() }
        var frame = try json(["id": id, "result": page], escaped: false)
        frame.append(10)
        let write = Task { @MainActor [frame] in try output.write(contentsOf: frame) }
        do {
          let result = try await HistoryPage.read(rpc, id: thread, before: "A")
          precondition(id == 6 && result.next.isEmpty && result.lines.isEmpty)
        } catch is Issue {
          precondition(id == 5)
        }
        try await write.value
      }
      print("PASS rust=\(rust) invalid history cursor rejected, valid terminal page after retry")
      print("PASS rust=\(rust) \(pieces.count * 2) raw/escaped chunks, split pipe, chat and history")
    }
  }

  static func checkSparseFields() throws {
    let mark = "\u{feff}", long = String(repeating: "x", count: 1 << 20)
    let body = String(repeating: "y", count: 52)
    let rows = (0..<3200).map { i in
      #"{"id":"\#(i)","items":[{"type":"agentMessage","text":"\#(body)"}]}"#
    }.joined(separator: ",")
    for encoded in [mark, "\\uFeFf"] {
      let delta = #"{"params":{"delta":"\#(encoded)\#(long)"}}"#
      let packet = WireJSON.object(Data(delta.utf8))!
      precondition(packet.obj("params").str("delta").utf8.elementsEqual((mark + long).utf8))
      let wire = #"{"result":{"data":[\#(rows)],"nextCursor":"\#(encoded)more"}}"#
      let result = WireJSON.object(Data(wire.utf8))!.obj("result")
      precondition(result.str("nextCursor").utf8.elementsEqual((mark + "more").utf8))
      let data = result.rows("data")
      precondition(data.count == 3200)
      for (index, row) in data.enumerated() {
        precondition(row.str("id") == String(index) && row.rows("items")[0].str("text") == body)
      }
    }
    // An unrelated long row can put the only marked key in the opposite byte half.
    for pos in [1, 3] {
      var data = Array(repeating: ["text": "unchanged"], count: 5)
      data[pos] = [mark + "key": "found"]
      data[pos == 1 ? 0 : 4] = ["text": body + long.prefix(8192)]
      let wire = try JSONSerialization.data(withJSONObject: ["data": data])
      let rows = WireJSON.object(wire)!["data"] as! [[String: String]]
      precondition(rows == data && rows[pos].keys.first!.utf8.elementsEqual((mark + "key").utf8))
    }
    let several = #"{"params":{"delta":"\uFEFF"," \uFEFF":"1","\uFEFF":"2"},"result":{"nextCursor":" \uFEFF"}}"#
    let packet = WireJSON.object(Data(several.utf8))!
    let params = packet.obj("params")
    precondition(params.str("delta").utf8.elementsEqual(mark.utf8))
    precondition(params.str(" " + mark) == "1" && params.str(mark) == "2")
    precondition(packet.obj("result").str("nextCursor").utf8.elementsEqual((" " + mark).utf8))
    print("PASS sparse raw/escaped 1 MiB delta, 3200 history rows, skewed and spaced keys")
  }

  // Opt-in diagnostic. The first two timings cover the receiver and flush
  // before the probe touches UTF-8. The last two time the same mutable copy.
  private struct StorageSample: Sendable {
    var direct: Bool
    var mainThread: Bool
    var contiguous: Bool
    var work, flush, first, again: UInt64
    var arrival: UInt64 = 0
  }

  @inline(never) nonisolated private static func byteCount(_ text: inout String) -> Int {
    text.withUTF8 { $0.count }
  }

  nonisolated private static func measureStorage(_ text: String, direct: Bool, work: UInt64,
    flush: UInt64) -> StorageSample
  {
    var copy = text
    let was = copy.isContiguousUTF8
    let start = DispatchTime.now().uptimeNanoseconds
    let first = byteCount(&copy)
    let middle = DispatchTime.now().uptimeNanoseconds
    let again = byteCount(&copy)
    let end = DispatchTime.now().uptimeNanoseconds
    precondition(copy.isContiguousUTF8 && first == again)
    return StorageSample(direct: direct, mainThread: Thread.isMainThread, contiguous: was,
      work: work, flush: flush, first: middle - start, again: end - middle)
  }

  private static func storageReport(_ label: String, _ samples: [StorageSample]) {
    func cost(_ path: KeyPath<StorageSample, UInt64>) -> String {
      let values = samples.map { Double($0[keyPath: path]) / 1e6 }.sorted()
      let n = values.count
      return String(format: "%.5f/%.5f", values[(n - 1) / 2], values[(n * 95 - 1) / 100])
    }
    print(label, "n", samples.count, "direct", samples.filter(\.direct).count,
      "mainThread", samples.filter(\.mainThread).count, "alreadyUTF8", samples.filter(\.contiguous).count,
      "P50/P95 ms toCallback", cost(\.arrival), "work", cost(\.work), "flush", cost(\.flush),
      "first", cost(\.first), "repeat", cost(\.again))
    if samples.contains(where: { !$0.contiguous }) {
      print("INSPECT", label, "non-contiguous before first access")
    }
  }

  static func checkStorage() async throws {
    let mark = "\u{feff}", long = String(repeating: "x", count: 1 << 20)
    let cases = [
      ("ascii", "", "", long), ("raw", mark, mark, long), ("escaped", "\\uFEFF", mark, long),
      ("chinese", "中", "中", long), ("escapedChinese", "\\u4E2D", "中", long),
      ("compact", mark, mark, "中🙂e\u{301}"),
    ]
    let warm = 3, count = 20
    var readers = [false]
    #if TANDEM_RUST
      readers.append(true)
    #endif
    for (name, encoded, decoded, body) in cases {
      let raw = #"{"method":"item/agentMessage/delta","params":{"threadId":"thread","turnId":"turn","itemId":"item","delta":"\#(encoded)\#(body)"}}"#
      let packet = Data(raw.utf8), frame = packet + Data([10])
      let expected = decoded + body
      // Isolate Foundation parsing plus the actual protection/restoration
      // from scheduling. Do not exercise the same string again on the pipe.
      let detached = await Task.detached {
        var samples = [StorageSample]()
        for i in 0..<(warm + count) {
          let t = DispatchTime.now().uptimeNanoseconds
          let text = WireJSON.object(packet)!.obj("params").str("delta")
          let work = DispatchTime.now().uptimeNanoseconds - t
          let sample = measureStorage(text, direct: false, work: work, flush: 0)
          precondition(text.utf8.elementsEqual(expected.utf8))
          if i >= warm { samples.append(sample) }
        }
        return samples
      }.value
      storageReport("detached \(name) bytes \(packet.count)", detached)
      for rust in readers {
        let pipe = Pipe(), output = pipe.fileHandleForWriting
        let chat = Chat(.codex, Session(id: "thread", title: "fixture", cwd: "/tmp"), "/tmp")
        chat.running = true
        let rpc = chat.rpc, event = rpc.onEvent!
        let (stream, notify) = AsyncStream<StorageSample>.makeStream()
        var reader = stream.makeAsyncIterator()
        func observe(_ direct: Bool, _ deliver: () -> Void) {
          MainActor.preconditionIsolated()
          let t = DispatchTime.now().uptimeNanoseconds
          deliver()
          let applied = DispatchTime.now().uptimeNanoseconds
          chat.flushText()
          let end = DispatchTime.now().uptimeNanoseconds
          precondition(chat.lines.count == 1 && chat.lines[0].id == "turn/item")
          var sample = measureStorage(chat.lines[0].text, direct: direct,
            work: applied - t, flush: end - applied)
          sample.arrival = t
          notify.yield(sample)
        }
        rpc.onEvent = { method, params, id in
          observe(false) { event(method, params, id) }
        }
        #if TANDEM_RUST
          let delta = rpc.onDelta!
          rpc.onDelta = { value in observe(true) { delta(value) } }
        #endif
        rpc.onLoss = { _ in notify.finish() }
        rpc.startReading(pipe.fileHandleForReading, engine: .codex, useRust: rust)
        let watchdog = Task {
          try await Task.sleep(for: .seconds(45))
          notify.finish()
        }
        defer {
          watchdog.cancel()
          try? output.close()
          chat.close()
        }
        let prefix = "已有正文🙂\n"
        var fresh = [StorageSample](), append = [StorageSample]()
        for i in 0..<(warm + count) {
          for j in 0..<2 {
            let continuing = (i + j).isMultiple(of: 2)
            chat.lines = continuing ? [Line(id: "turn/item", kind: .agent, text: prefix)] : []
            // Include scheduling, writing, reading and decoding up to the callback.
            let sent = DispatchTime.now().uptimeNanoseconds
            try await Task.detached { try output.write(contentsOf: frame) }.value
            guard var sample = await reader.next() else { throw Issue("missing storage sample") }
            sample.arrival -= sent
            precondition(sample.direct == (rust && name == "compact"))
            let wanted = continuing ? prefix + expected : expected
            precondition(chat.lines[0].text.utf8.elementsEqual(wanted.utf8))
            if i >= warm {
              if continuing { append.append(sample) } else { fresh.append(sample) }
            }
          }
        }
        storageReport("pipe \(name) rust=\(rust) fresh", fresh)
        storageReport("pipe \(name) rust=\(rust) append", append)
      }
    }
    print("PASS exact UTF-8, first and repeated access, fresh and appended pipe delivery")
  }

  // Hold delivery until a fence, then run all callbacks in one MainActor turn.
  // This keeps the clock from consuming partial output between arrivals.
  private struct PendingDelivery {
    let direct: Bool
    let deliver: @MainActor () -> Void
    let field: @MainActor () -> String
  }

  private struct Burst {
    let name, method, prefix, wirePrefix: String
    let count, width: Int

    init(_ name: String, _ method: String, _ prefix: String, _ wire: String,
      _ count: Int, _ width: Int)
    {
      self.name = name
      self.method = method
      self.prefix = prefix
      wirePrefix = wire
      self.count = count
      self.width = width
    }

    func makeInput() -> (Data, [String]) {
      var frame = Data(), expected = [String]()
      for index in 0..<count {
        let suffix = count == 1 ? "" : String(index)
        let body = name == "allChinese" ? String(repeating: "中", count: width / 3)
          : String(repeating: "x", count: width - suffix.utf8.count) + suffix
        let line = #"{"method":"\#(method)","params":{"threadId":"thread","turnId":"turn","itemId":"item","delta":"\#(wirePrefix)\#(body)"}}"#
        expected.append(prefix + body)
        frame.append(contentsOf: line.utf8)
        frame.append(10)
      }
      frame.append(contentsOf: "{\"method\":\"fixture/end\"}\n".utf8)
      return (frame, expected)
    }
  }

  static func checkCoalescing(requireNative: Bool = true) async throws {
    let reply = "item/agentMessage/delta", tool = "item/commandExecution/outputDelta"
    let plan = "item/plan/delta", mark = "\u{feff}", large = 1 << 20
    let cases = [
      Burst("ascii", reply, "", "", 1, large),
      Burst("wide", reply, "中", "中", 1, large),
      Burst("escaped", reply, "中", "\\u4e2D", 1, large),
      Burst("allChinese", reply, "", "", 1, large),
      Burst("marker", reply, mark, mark, 1, large),
      Burst("escapedMarker", reply, mark, "\\uFEFF", 1, large),
      Burst("eight", reply, "中", "中", 8, 128 << 10),
      Burst("four", reply, "中", "\\u4E2D", 4, 256 << 10),
      Burst("tool", tool, "中", "中", 8, 128 << 10),
      Burst("plan", plan, "中", "\\u4e2d", 4, 256 << 10),
      Burst("small", reply, "中", "中", 1, 1024),
      Burst("short", reply, "中🙂e\u{301}", "中🙂e\\u0301", 32, 16),
      Burst("tinyTool", tool, "中", "\\u4E2D", 8, 1024),
      Burst("tinyPlan", plan, mark, "\\uFEFF", 4, 1024),
    ]
    for test in cases {
      try await checkBurst(test, rust: false, requireNative: requireNative)
      #if TANDEM_RUST
        if test.width <= 1024 || test.name == "eight" || test.name == "tool" {
          try await checkBurst(test, rust: true, requireNative: requireNative)
        }
      #endif
    }
    print("PASS coalescing, payload bytes, delivery order, route and final flush")
  }

  private static func checkBurst(_ test: Burst, rust: Bool, requireNative: Bool) async throws {
    let (frame, expected) = test.makeInput()
    let pipe = Pipe(), output = pipe.fileHandleForWriting
    let chat = Chat(.codex, Session(id: "thread", title: "fixture", cwd: "/tmp"), "/tmp")
    chat.running = true
    let rpc = chat.rpc, event = rpc.onEvent!
    let (cuts, notify) = AsyncStream<Int>.makeStream()
    var reader = cuts.makeAsyncIterator(), pending = [PendingDelivery]()
    rpc.onEvent = { method, params, id in
      if method == "fixture/end" { notify.yield(pending.count); return }
      precondition(method == test.method && id == nil)
      pending.append(PendingDelivery(direct: false, deliver: { event(method, params, id) },
        field: { params.str("delta") }))
    }
    #if TANDEM_RUST
      let direct = rpc.onDelta!
      rpc.onDelta = { delta in
        precondition(delta.method == test.method)
        pending.append(PendingDelivery(direct: true, deliver: { direct(delta) }, field: { delta.text }))
      }
    #endif
    rpc.onLoss = { _ in notify.finish() }
    rpc.startReading(pipe.fileHandleForReading, engine: .codex, useRust: rust)
    let timeout = Task {
      try await Task.sleep(for: .seconds(60))
      notify.finish()
    }
    defer { timeout.cancel(); try? output.close(); chat.close() }

    let seed: Line
    if test.method == "item/agentMessage/delta" {
      seed = Line(id: "turn/item", kind: .agent, text: "已有正文🙂\n")
    } else if test.method == "item/commandExecution/outputDelta" {
      seed = Chat.line(["id": "item", "type": "commandExecution", "status": "inProgress",
        "command": "fixture"], turn: "turn", started: true)!
    } else {
      seed = Line(id: "turn/item", kind: .tool, text: "计划\n")
    }
    let joined = expected.joined(), warm = 2, count = 10
    let labels = ["ready", "enqueue", "flush", "first", "repeat", "total"]
    for continuing in [false, true] {
      var costs = Array(repeating: [Double](), count: labels.count)
      var contiguous = 0, rows = 0, accelerated = 0
      let wanted = continuing ? seed.text + joined : joined
      for i in 0..<(warm + count) {
        chat.lines = continuing ? [seed] : []
        let sent = DispatchTime.now().uptimeNanoseconds
        try await Task.detached { try output.write(contentsOf: frame) }.value
        let received = await reader.next()
        precondition(received == test.count && pending.count == test.count)
        MainActor.preconditionIsolated()
        let t = DispatchTime.now().uptimeNanoseconds
        for entry in pending { entry.deliver() }
        let applied = DispatchTime.now().uptimeNanoseconds
        chat.flushText()
        let end = DispatchTime.now().uptimeNanoseconds
        precondition(chat.lines.count == 1 && chat.lines[0].id == seed.id && chat.lines[0].kind == seed.kind)
        let sample = measureStorage(chat.lines[0].text, direct: false, work: applied - t,
          flush: end - applied)
        // Inspect the actual delivered dictionary values only after all timed accesses.
        for (entry, bytes) in zip(pending, expected) {
          let field = entry.field()
          precondition(entry.direct == (rust && test.width <= 1024))
          if i >= warm {
            if field.isContiguousUTF8 { contiguous += 1 }
            if entry.direct { accelerated += 1 }
          }
          precondition(field.utf8.elementsEqual(bytes.utf8))
        }
        precondition(chat.lines[0].text.utf8.elementsEqual(wanted.utf8))
        pending.removeAll(keepingCapacity: true)
        if i >= warm {
          if sample.contiguous { rows += 1 }
          let ns = [t - sent, sample.work, sample.flush, sample.first, sample.again, end - sent]
          for j in labels.indices { costs[j].append(Double(ns[j]) / 1e6) }
        }
      }
      let report = labels.indices.map { i -> String in
        let values = costs[i].sorted()
        return labels[i] + "=" + String(format: "%.5f/%.5f",
          values[(count - 1) / 2], values[(count * 95 - 1) / 100])
      }.joined(separator: " ")
      print("burst", test.name, "rust", rust, continuing ? "append" : "fresh", "n", count,
        "direct", accelerated, "fields", contiguous, "/", test.count * count, "rows", rows,
        "ms P50/P95", report)
      if requireNative { precondition(contiguous == test.count * count && rows == count) }
    }
  }

  // Send actual notifications through both readers. Missing stdout must not
  // erase deltas. An explicit aggregate may correct or clear them.
  static func checkCommandOutput() async throws {
    for rust in [false, true] {
      let pipe = Pipe(), output = pipe.fileHandleForWriting
      let chat = Chat(.codex, Session(id: "thread", title: "fixture", cwd: "/tmp"), "/tmp")
      chat.running = true
      let rpc = chat.rpc, event = rpc.onEvent!
      let (cuts, notify) = AsyncStream<Int>.makeStream()
      var reader = cuts.makeAsyncIterator(), arrivals = 0
      rpc.onEvent = { method, params, id in
        if method == "fixture/end" { notify.yield(arrivals); return }
        event(method, params, id)
        if method == "item/completed" { arrivals += 1 }
      }
      #if TANDEM_RUST
        var direct = 0
        let receive = rpc.onDelta!
        rpc.onDelta = { delta in direct += 1; receive(delta) }
      #endif
      rpc.onLoss = { _ in notify.finish() }
      chat.rpc.startReading(pipe.fileHandleForReading, engine: .codex, useRust: rust)
      let timeout = Task {
        try await Task.sleep(for: .seconds(30))
        notify.finish()
      }
      defer { timeout.cancel(); try? output.close(); chat.close() }
      let cases: [(String, Any?, String)] = [
        ("A\nB\n", "A\n", "A\n"), ("é\n", "e\u{301}\n", "e\u{301}\n"),
        ("a\u{340}\n", "a\u{300}\n", "a\u{300}\n"), ("A\nB\n", "", ""),
        ("A\nB\n", nil, "A\nB\n"), ("原文🙂\n", NSNull(), "原文🙂\n"),
        ("old", "\u{feff}new\r\n", "\u{feff}new\r\n"),
      ]
      var block = Data(), items = [JSON](), expected = [String]()
      func emit(_ method: String, _ params: JSON) throws {
        var body = params
        body["threadId"] = "thread"
        body["turnId"] = "turn"
        block.append(try JSONSerialization.data(withJSONObject: ["method": method, "params": body]))
        block.append(10)
      }
      for early in [false, true] {
        for (streamed, aggregate, wanted) in cases {
          let key = String(expected.count), command = "fixture\n" + key
          var item: JSON = ["id": key, "type": "commandExecution", "command": command, "status": "inProgress"]
          if !early { try emit("item/started", ["item": item]) }
          let scalars = streamed.unicodeScalars
          for value in [String(scalars.prefix(1)), String(scalars.dropFirst())] {
            try emit("item/commandExecution/outputDelta", ["itemId": key, "delta": value])
          }
          item["status"] = "completed"
          if let aggregate { item["aggregatedOutput"] = aggregate }
          try emit("item/completed", ["item": item])
          try emit("item/commandExecution/outputDelta", ["itemId": key, "delta": "late"])
          items.append(item)
          expected.append(command + "\n" + wanted)
        }
      }
      try emit("fixture/end", [:])
      try await Task.detached { [block] in try output.write(contentsOf: block) }.value
      let end = await reader.next()
      precondition(end == expected.count)
      chat.flushText()
      func check() {
        precondition(chat.lines.count == expected.count)
        for i in expected.indices {
          precondition(chat.lines[i].id == "turn/" + String(i))
          precondition(chat.lines[i].text.utf8.elementsEqual(expected[i].utf8))
        }
      }
      check()
      #if TANDEM_RUST
        precondition(direct == (rust ? expected.count * 3 : 0))
      #endif
      let page = HistoryPage([["id": "turn", "status": "completed", "items": items]])
      precondition(page.reconciledTail(with: chat.lines) == nil)
      print("PASS command notifications rust", rust, expected.count, "early/ordered corrections and history")
    }
  }

  // Opt in explicitly. Measure actual RPC -> Chat delivery before inspecting
  // the original field. No notification here executes a command.
  static func checkCommandStorage(requireNative: Bool = true) async throws {
    let long = String(repeating: "x", count: 1 << 20)
    let chinese = String(repeating: "中", count: (1 << 20) / 3)
    let cases = [
      ("short", "中", "中"), ("1KiB", "中" + String(long.prefix(1024)), "中" + String(long.prefix(1024))),
      ("ascii", long, long), ("wide", "中" + long, "中" + long),
      ("escaped", "\\u4E2d" + long, "中" + long), ("allChinese", chinese, chinese),
      ("marker", "\\uFEFF" + long, "\u{feff}" + long),
    ]
    var modes = [false]
    #if TANDEM_RUST
      modes.append(true)
    #endif
    for rust in modes {
      let pipe = Pipe(), output = pipe.fileHandleForWriting
      let chat = Chat(.codex, Session(id: "thread", title: "fixture", cwd: "/tmp"), "/tmp")
      chat.running = true
      let rpc = chat.rpc, event = rpc.onEvent!
      let (cuts, notify) = AsyncStream<StorageSample>.makeStream()
      var reader = cuts.makeAsyncIterator()
      rpc.onEvent = { method, params, id in
        MainActor.preconditionIsolated()
        let t = DispatchTime.now().uptimeNanoseconds
        event(method, params, id)
        let end = DispatchTime.now().uptimeNanoseconds
        let item = params.obj("item")
        let field = item.str(item.str("type") == "agentMessage" ? "text" : "aggregatedOutput")
        var sample = measureStorage(field, direct: false, work: end - t, flush: 0)
        sample.arrival = t
        notify.yield(sample)
      }
      rpc.onLoss = { _ in notify.finish() }
      chat.rpc.startReading(pipe.fileHandleForReading, engine: .codex, useRust: rust)
      let timeout = Task {
        try await Task.sleep(for: .seconds(90))
        notify.finish()
      }
      defer { timeout.cancel(); try? output.close(); chat.close() }
      var sequence = 0
      for (name, raw, value) in cases {
        for kind in ["command", "start", "reply"] {
          let reply = kind == "reply"
          let method = kind == "start" ? "item/started" : "item/completed"
          let status = kind == "start" ? "inProgress" : "completed"
          let wanted = reply ? value : "echo sample\n" + value
          let type = reply ? "agentMessage" : "commandExecution"
          let field = reply ? "text" : "aggregatedOutput"
          var samples = [StorageSample](), total = [Double]()
          for i in 0..<22 {
            sequence += 1
            let key = String(sequence)
            // The reply was already streamed. Include the production
            // equality check in the measured receiver work.
            chat.lines = reply ? [Line(id: "turn/" + key, kind: .agent, text: value)] : []
            let json = #"{"method":"\#(method)","params":{"threadId":"thread","turnId":"turn","item":{"type":"\#(type)","id":"\#(key)","command":"echo sample","status":"\#(status)","\#(field)":"\#(raw)"}}}"#
            let frame = Data(json.utf8) + Data([10])
            let sent = DispatchTime.now().uptimeNanoseconds
            try await Task.detached { try output.write(contentsOf: frame) }.value
            guard var sample = await reader.next() else { throw Issue("missing aggregate") }
            sample.arrival -= sent
            guard let row = chat.lines.first else { throw Issue("missing item") }
            precondition(chat.lines.count == 1 && row.id == "turn/" + key)
            precondition(reply ? row.kind == .agent : row.activity?.kind == .shell)
            precondition(row.text.utf8.elementsEqual(wanted.utf8))
            if i >= 2 {
              samples.append(sample)
              total.append(Double(sample.arrival + sample.work) / 1e6)
            }
          }
          total.sort()
          let elapsed = String(format: "%.5f/%.5f", total[9], total[18])
          let label = reply ? "reply" : "aggregate"
          storageReport("\(label) \(name) \(method) rust=\(rust) total=\(elapsed)", samples)
          if requireNative { precondition(samples.allSatisfy(\.contiguous)) }
        }
      }
    }
    print("PASS command and reply item fields, notification to Chat, exact text, order and storage")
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

  // Carry an incomplete packet across writes. Each fence must arrive after
  // all complete messages but before the next partial message can finish.
  static func checkReadBoundaries() async throws {
    let start = #"{"method":"item/agentMessage/delta","params":{"threadId":"t","turnId":"s","itemId":"a","delta":""#
    let fence = Data((#"{"method":"fixture/cut"}"# + "\n").utf8)
    let marker = "\u{feff}中🙂"
    let sizes = [8191, 8192, 8193, 32767, 32768, 32769, 65535, 65536, 65537]
    for (engine, rust) in [(Engine.codex, false), (.codex, true), (.agy, true)] {
      let rpc = RPC(), pipe = Pipe(), output = pipe.fileHandleForWriting
      let (cuts, notify) = AsyncStream<Int>.makeStream()
      var reader = cuts.makeAsyncIterator(), received = [Data](), expected = [Data]()
      rpc.onEvent = { method, params, id in
        if method == "fixture/cut" { notify.yield(received.count); return }
        precondition(method == "item/agentMessage/delta" && id == nil)
        received.append(Data(params.str("delta").utf8))
      }
      var closed = false
      rpc.onLoss = { _ in closed = true; notify.finish() }
      rpc.startReading(pipe.fileHandleForReading, engine: engine, useRust: rust)
      let watchdog = Task {
        try await Task.sleep(for: .seconds(15))
        notify.finish()
      }
      defer { watchdog.cancel(); try? output.close(); rpc.close() }
      var carry = Data()
      for (i, size) in sizes.enumerated() {
        let end = i.isMultiple(of: 2) ? "\"}}\r\n" : "\"}}\n"
        let text = String(repeating: "x", count: size - start.utf8.count - end.utf8.count)
        let row = Data((start + text + end).utf8)
        precondition(row.count == size)
        var bytes = carry
        bytes.append(contentsOf: "\n\r\n{broken\n[]\n".utf8)
        bytes.append(row)
        expected.append(Data(text.utf8))
        bytes.append(fence)
        let next = marker + String(i)
        let tail = Data((start + next + end).utf8)
        let split = start.utf8.count + i + 1
        bytes.append(tail[..<split])
        carry = Data(tail[split...])
        try await Task.detached { [bytes] in try output.write(contentsOf: bytes) }.value
        let count = await reader.next()
        precondition(count == expected.count && received == expected)
        if i != sizes.count - 1 { expected.append(Data(next.utf8)) }
      }
      // Drop the last incomplete record and check that no buffered bytes replay.
      try output.close()
      let extra = await reader.next()
      precondition(extra == nil && closed && received == expected)
      print("PASS \(engine) rust=\(rust) \(sizes.count) fences, \(received.count) exact packets, partial EOF")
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
