import Foundation
#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

// This executable uses the real RPC and both decoders without AppKit, an
// external CLI or an account. Only the page's UI model is replaced here.
struct HistoryPage {
  let ids: [String]
  var next = ""
  init(_ rows: [JSON]) { ids = rows.map { $0.str("id") } }
}

@main @MainActor struct PipeTest {
  static func main() async throws {
    signal(SIGPIPE, SIG_IGN)
    // A blocking task per idle session can starve even the Swift timer
    // used to fail the test. Keep the watchdog outside the executor.
    alarm(25)
    defer { alarm(0) }
    if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--peer" {
      try peer(CommandLine.arguments[2])
      return
    }
    try checkLaunchers()
    checkListCapabilities()
    for id in [0, 1, -1, Int.max] { precondition(WireJSON.integerID(id) == id) }
    for invalid in [false, true, "1", 1.25, NSNull()] as [Any] {
      precondition(WireJSON.integerID(invalid) == nil)
    }
    checkEscapes()
    unusedDrafts()
    try await idleConnections()
    try await orderedOutput(rust: false)
    try await userImages(rust: false)
    #if TANDEM_RUST
      try await orderedOutput(rust: true)
      try await userImages(rust: true)
    #endif
    try await timeoutAndClose()
    try await peerLifecycle()
    try await withdrawQueuedPrompt()
    try await writerLifecycle()
  }

  static func checkListCapabilities() {
    for (token, scoped, included) in [
      ("tandem/0.130.0", false, false), ("tandem/0.146.0", false, false),
      ("tandem/0.168.0-alpha.1", false, false), ("tandem/0.168.0", true, false),
      ("tandem/0.170.5", true, false), ("tandem/0.171.0-alpha.3", true, false),
      ("tandem/0.171.0", true, true), ("tandem/0.172.0-alpha.1", true, true),
      ("tandem/1.0.0", true, true),
    ] {
      let agent = token + " (Mac OS; arm64) unknown (tandem; 0.16.0)"
      precondition(RPC.supportsScopedSearch(agent) == scoped)
      precondition(RPC.supportsIncludedThreadIDs(agent) == included)
    }
    for token in ["", "other/0.180.0", "tandem/0.180", "tandem/0.180.0x", "tandem/0.0180.0",
      "tandem/0.180.0-alpha..1", "tandem/0.999999999999999999999.0"] {
      let agent = token + " (tandem; 0.180.0)"
      precondition(!RPC.supportsScopedSearch(agent) && !RPC.supportsIncludedThreadIDs(agent))
    }
    let iPhone = "codex_chatgpt_ios_remote/0.180.0 (Mac OS; arm64) (tandem; 0.16.0)"
    precondition(RPC.supportsIncludedThreadIDs(RPC.daemonAgent(iPhone)))
    precondition(!RPC.supportsIncludedThreadIDs(RPC.daemonAgent("broken (tandem/0.180.0)")))
    print("PASS separate Codex account and thread ID filter version gates")
  }

  static func checkEscapes() {
    // Exercise both sides of the sparse/dense scan boundary. A literal
    // backslash followed by uFEFF must stay distinct from the scalar.
    for count in [0, 1, 7, 8, 9, 31] {
      let prefix = String(repeating: #"x\n"#, count: count)
      let actual = String(repeating: "x\n", count: count)
      for marker in [#"\uFeFF"#, "\u{feff}"] {
        let line = #"{"params":{"delta":"\#(prefix)\#(marker)\\uFEFF"}}"#
        let decoded = WireJSON.object(Data(line.utf8))?.obj("params").str("delta")
        precondition(decoded?.utf8.elementsEqual((actual + "\u{feff}\\uFEFF").utf8) == true)
      }
    }
    print("PASS sparse and dense JSON escapes, raw marker and literal backslash")
  }

  static func checkLaunchers() throws {
    let key = "CODEX_INTERNAL_APP_SERVER_REMOTE_CONTROL_DISABLED"
    let inherited = [key: "0", "OPENAI_API_KEY": "never-forward"]
    let tool = AgentExecutable(url: URL(fileURLWithPath: "/bin/codex"), path: "/bin")
    for proxies in [true, false] {
      let env = tool.serverEnvironment(inherited, engine: .codex, proxies: proxies)
      precondition(env[key] == "1" && env["OPENAI_API_KEY"] == nil)
      precondition(tool.serverEnvironment(inherited, engine: .agy, proxies: proxies)[key] == nil)
    }
    print("PASS Remote isolation for Codex chat and one-shot launchers")
    let fs = FileManager.default
    let home = fs.temporaryDirectory.appendingPathComponent("开发 目录 \(UUID())", isDirectory: true)
    defer { try? fs.removeItem(at: home) }
    let project = home.appendingPathComponent("project")
    let brew = home.appendingPathComponent("homebrew/bin")
    let local = home.appendingPathComponent(".local/bin")
    let versions = home.appendingPathComponent(".nvm/versions/node")
    let pnpm = home.appendingPathComponent("Library/pnpm/bin")
    func stub(_ folder: URL, _ name: String, _ result: Int? = nil) throws {
      try fs.createDirectory(at: folder, withIntermediateDirectories: true)
      let file = folder.appendingPathComponent(name)
      let script = result.map { "#!/bin/sh\nexit \($0)\n" } ?? "#!/usr/bin/env node\n"
      try Data(script.utf8).write(to: file)
      try fs.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    }
    func find(_ engine: Engine = .codex) throws -> AgentExecutable {
      try AgentExecutable.find(engine, home: home.path, system: [brew.path])
    }
    // The launcher needs its own node even when another one is installed.
    // Use the kernel's actual shebang handling with no inherited PATH.
    func check(_ folder: URL, exit: Int32) throws {
      let tool = try find()
      precondition(tool.url.path == folder.appendingPathComponent("codex").path)
      let proc = Process()
      proc.executableURL = tool.url
      proc.currentDirectoryURL = project
      proc.environment = ["PATH": tool.path]
      try proc.run()
      proc.waitUntilExit()
      precondition(proc.terminationReason == .exit && proc.terminationStatus == exit)
    }
    try stub(project, "codex", 99)
    try stub(project, "node", 99)
    try stub(home, ".zshrc", 99)
    try fs.createDirectory(at: local.appendingPathComponent("codex"), withIntermediateDirectories: true)
    try stub(versions.appendingPathComponent("v999.invalid/bin"), "codex", 99)
    do { _ = try find(); preconditionFailure("accepted a non-command") }
    catch AgentExecutable.Missing.command(.codex) {}
    try fs.removeItem(at: local.appendingPathComponent("codex"))
    try stub(local, "codex")
    do { _ = try find(); preconditionFailure("missing npm runtime") }
    catch AgentExecutable.Missing.node {}
    try stub(brew, "codex", 22)
    try check(brew, exit: 22)
    try fs.removeItem(at: brew.appendingPathComponent("codex"))
    try fs.removeItem(at: local.appendingPathComponent("codex"))
    let older = versions.appendingPathComponent("v22.9.0/bin")
    let newer = versions.appendingPathComponent("v22.10.0/bin")
    try stub(older, "node", 19)
    try stub(newer, "node", 20)
    try stub(older, "codex")
    try stub(newer, "codex")
    try check(newer, exit: 20)
    try stub(pnpm, "codex")
    try check(pnpm, exit: 20)
    try stub(brew, "codex", 31)
    try stub(brew, "node", 32)
    try check(brew, exit: 31)
    try fs.createSymbolicLink(at: local.appendingPathComponent("codex"),
      withDestinationURL: older.appendingPathComponent("codex"))
    try check(local, exit: 19)
    try stub(pnpm, "agy", 99)
    do { _ = try find(.agy); preconditionFailure("changed ACP discovery") }
    catch AgentExecutable.Missing.command(.agy) {}
    print("PASS Finder CLI discovery, nvm version order, paired node, pnpm, local and Homebrew precedence")
  }

  // Reuse this binary as an offline server. Stop reading until the parent
  // opens the gate, so a large write reliably backs up the next request.
  static func peer(_ gate: String) throws {
    func packet() -> JSON? {
      guard let line = readLine() else { return nil }
      return WireJSON.object(Data(line.utf8))
    }
    func reply(_ json: JSON) throws {
      var bytes = try JSONSerialization.data(withJSONObject: json)
      bytes.append(10)
      try FileHandle.standardOutput.write(contentsOf: bytes)
    }
    let hello = packet()
    precondition(hello?.str("method") == "initialize")
    if gate == "reject" {
      try reply(["id": 1, "error": ["message": "fixture rejected"]])
      precondition(readLine() == nil)
      return
    }
    let ordinary = gate.hasPrefix("tandem/")
    if ordinary { precondition(hello?.obj("params").obj("capabilities").isEmpty == true) }
    try reply(["id": 1, "result": ["userAgent": ordinary ? gate : "tandem/0.180.0"]])
    precondition(packet()?.str("method") == "initialized")
    if gate.hasPrefix("writer-") {
      let call = packet()
      if gate == "writer-resume" {
        precondition(call?.str("method") == "thread/resume")
        // No acknowledgement, although the server may already own the writer.
      } else {
        precondition(call?.str("method") == "thread/start")
        try reply(["id": 2, "result": ["thread": ["id": gate]]])
        if gate == "writer-drop" { precondition(readLine() == nil) }
      }
      _ = close(STDOUT_FILENO)
      usleep(350_000)
      return
    }
    precondition(packet()?.str("method") == "fixture/pause")
    try reply(["id": 2, "result": JSON()])
    if ordinary { precondition(readLine() == nil); return }
    while !FileManager.default.fileExists(atPath: gate) { usleep(5_000) }
    var late = false, bulk = false, answered = false, received = false
    var pageID: Int?
    while let p = packet() {
      switch p.str("method") {
      case "fixture/bulk":
        bulk = p.obj("params").str("text").utf8.count == 1 << 20
        try reply(["id": p["id"]!, "result": ["intact": bulk]])
      case "fixture/expired", "fixture/withdrawn", "thread/list": late = true
      case "fixture/no-reply": received = true
      case "thread/turns/list":
        pageID = p["id"] as? Int
        try reply(["method": "fixture/reading"])
      case "fixture/prompt":
        let params = p.obj("params")
        let bytes = Data(base64Encoded: params.str("photo"))
        let intact = bytes == Data(repeating: 255, count: 1 << 20) &&
          params.str("text") == "图/片\n🙂" && params["responsive"] as? Bool == true
        try reply(["id": p["id"]!, "result": ["intact": intact]])
      case "fixture/check":
        if let id = pageID {
          try reply(["id": id, "result": ["data": [["id": "stale"]]]])
          pageID = nil
        }
        try reply(["id": p["id"]!, "result": [
          "bulk": bulk, "late": late, "answered": answered, "received": received,
        ]])
      default: answered = p["id"] as? Int == 3 && p.obj("result").str("answer") == "ok"
      }
    }
  }

  static func writerLifecycle() async throws {
    for mode in ["writer-resume", "writer-start", "writer-drop"] {
      let child = Process()
      child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
      child.arguments = ["--peer", mode]
      child.environment = [:]
      var client: RPC? = RPC()
      weak var ref = client
      var notified = 0
      client?.onLoss = { _ in notified += 1 }
      try await client!.launch(child, engine: .codex, useRust: false)
      if mode == "writer-resume" {
        do {
          _ = try await client!.call("thread/resume", ["threadId": mode], timeout: 2)
          preconditionFailure("Resume received a reply after EOF")
        } catch is CancellationError {}
      } else {
        _ = try await client!.call("thread/start", [:], timeout: 2)
      }
      if mode != "writer-drop" {
        for _ in 0..<100 where notified == 0 { try await Task.sleep(for: .milliseconds(5)) }
        client?.lost()
        client?.close()
        precondition(notified == 1)
      }
      client = nil
      try await RPC.waitForExit(of: "unrelated")
      precondition(child.isRunning && ref == nil)
      try await RPC.waitForExit(of: mode)
      precondition(!child.isRunning && child.terminationStatus == 0)
      print("PASS delayed exit, unrelated thread and RPC deallocation", mode)
    }
  }

  static func withdrawQueuedPrompt() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let gate = dir.appendingPathComponent("go")
    let rpc = RPC(), child = Process()
    defer { rpc.close() }
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    child.arguments = ["--peer", gate.path]
    child.environment = [:]
    try await rpc.launch(child, engine: .codex, useRust: false)
    _ = try await rpc.call("fixture/pause", [:], timeout: 3)
    var bulkQueued = false
    let upload = Task {
      try await rpc.call("fixture/bulk", timeout: 6, prepare: {
        ["text": String(repeating: "x", count: 1 << 20)]
      }, willSend: { bulkQueued = true })["intact"] as? Bool
    }
    // Make sure the larger packet is queued ahead of the prompt.
    for _ in 0..<200 where !bulkQueued { try await Task.sleep(for: .milliseconds(5)) }
    precondition(bulkQueued)
    var validated = false
    let withdrawn = Task {
      _ = try await rpc.call("fixture/withdrawn", timeout: 5, prepare: { ["text": "queued"] },
        willSend: { validated = true }, didWrite: { preconditionFailure("Withdrawn prompt was written") },
        withdrawablePrompt: true)
    }
    for _ in 0..<200 where !validated { try await Task.sleep(for: .milliseconds(5)) }
    precondition(validated && rpc.hasUnwrittenPrompt && rpc.withdrawQueuedPrompt())
    do { try await withdrawn.value; preconditionFailure("Withdrawn prompt succeeded") }
    catch let error as Issue { precondition(error.message == "排队已暂停，消息未发送。") }
    try Data().write(to: gate)
    let intact = try await upload.value
    let check = try await rpc.call("fixture/check", [:], timeout: 4)
    precondition(intact == true && check["late"] as? Bool == false && !rpc.hasUnwrittenPrompt)
    print("PASS withdraw a validated queued prompt before the blocked writer can claim it")
  }

  static func peerLifecycle() async throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: dir) }
    for mode in ["reject", "tandem/0.170.0", "tandem/0.171.0", dir.appendingPathComponent("go").path] {
      let rpc = RPC(), child = Process()
      precondition(!rpc.supportsIncludedThreadIDs)
      defer { rpc.close() }
      child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
      child.arguments = ["--peer", mode]
      child.environment = [:]
      rpc.experimentalSearch = !mode.hasPrefix("tandem/")
      if mode == "reject" {
        do {
          try await rpc.launch(child, engine: .codex, useRust: true)
          preconditionFailure("unexpected handshake success")
        } catch let error as Issue {
          precondition(error.message == "fixture rejected" && !rpc.connected)
        }
      } else if mode.hasPrefix("tandem/") {
        try await rpc.launch(child, engine: .codex, useRust: false)
        precondition(rpc.connected && !rpc.experimentalSearch)
        precondition(rpc.supportsIncludedThreadIDs == (mode == "tandem/0.171.0"))
        _ = try await rpc.call("fixture/pause", [:], timeout: 3)
        rpc.close()
      } else {
        try await rpc.launch(child, engine: .codex, useRust: true)
        precondition(rpc.connected && rpc.experimentalSearch && rpc.supportsIncludedThreadIDs)
        _ = try await rpc.call("fixture/pause", [:], timeout: 3)
        var writes = 0
        let upload = Task {
          let reply = try await rpc.call("fixture/bulk", timeout: 6, prepare: {
            ["text": String(repeating: "x", count: 1 << 20)]
          }, willSend: {}, didWrite: { writes += 1 })
          return reply["intact"] as? Bool == true
        }
        for _ in 0..<200 where !rpc.hasUnwrittenPrompt { try await Task.sleep(for: .milliseconds(5)) }
        precondition(rpc.hasUnwrittenPrompt && writes == 0)
        do {
          _ = try await rpc.call("fixture/expired", [:], timeout: 1)
          preconditionFailure("expected timeout behind a blocked writer")
        } catch let error as RPCTimeout { precondition(error.unsent) }
        precondition(rpc.hasUnwrittenPrompt && writes == 0)
        // Cancel both tasks while blocked. Only the history read may
        // disappear. The prompt must still finish and get its receipt.
        var queued = false
        let cancelled = Task {
          queued = true
          _ = try await rpc.call("thread/list", [:], timeout: 2)
        }
        for _ in 0..<200 where !queued { try await Task.sleep(for: .milliseconds(5)) }
        precondition(queued)
        cancelled.cancel()
        upload.cancel()
        // Replies to server requests have their own independent ID space.
        rpc.send(["id": 3, "result": ["answer": "ok"]])
        try Data().write(to: URL(fileURLWithPath: mode))
        do { try await cancelled.value; preconditionFailure("cancelled call succeeded") }
        catch is CancellationError {}
        let intact = try await upload.value
        for _ in 0..<200 where writes == 0 { try await Task.sleep(for: .milliseconds(5)) }
        precondition(intact && !rpc.hasUnwrittenPrompt && writes == 1)
        print("PASS queued timeout leaves a partial upload pending until its final byte is written")
        let check = try await rpc.call("fixture/check", [:], timeout: 4)
        precondition(check["bulk"] as? Bool == true && check["answered"] as? Bool == true)
        precondition(check["late"] as? Bool == false, "expired or cancelled read reached server")
        do {
          _ = try await rpc.call("fixture/no-reply", [:], timeout: 1)
          preconditionFailure("expected timeout after writing")
        } catch let error as RPCTimeout { precondition(!error.unsent) }
        let last = try await rpc.call("fixture/check", [:], timeout: 4)
        precondition(last["received"] as? Bool == true)
        // Sending a prompt cancels an in-flight history refresh. The
        // server may still reply to that read on the shared connection.
        var reading = false
        rpc.onEvent = { method, _, _ in reading = method == "fixture/reading" }
        let history = Task { _ = try await rpc.call("thread/turns/list", [:], timeout: 0) }
        for _ in 0..<200 where !reading { try await Task.sleep(for: .milliseconds(5)) }
        precondition(reading)
        history.cancel()
        do { try await history.value; preconditionFailure("cancelled read succeeded") }
        catch is CancellationError {}
        let fresh = try await rpc.call("fixture/check", [:], timeout: 4)
        precondition(fresh["bulk"] as? Bool == true && rpc.connected)
        print("PASS queued and in-flight cancellation, late page reply and shared pipe reuse")
        try await checkPreparation(rpc)
        rpc.close()
      }
      for _ in 0..<200 where child.isRunning { try await Task.sleep(for: .milliseconds(10)) }
      precondition(!child.isRunning && child.terminationStatus == 0)
    }
    print("PASS subprocess handshake, rejection, queued timeout, independent reply IDs and clean exit")
  }

  static func checkPreparation(_ rpc: RPC) async throws {
    // Simulate a stop while the outgoing payload is being prepared.
    do {
      _ = try await rpc.call("fixture/expired", timeout: 2, prepare: { [:] },
        willSend: { throw CancellationError() })
      preconditionFailure("a cancelled prompt was submitted")
    } catch is CancellationError {}
    var sent = 0
    let reply = try await rpc.call("fixture/prompt", timeout: 4, prepare: {
      // This times out if the serializer is holding the main queue.
      let gate = DispatchSemaphore(value: 0)
      DispatchQueue.main.async { gate.signal() }
      let responsive = gate.wait(timeout: .now() + 2) == .success
      return ["text": "图/片\n🙂", "photo": Data(repeating: 255, count: 1 << 20).base64EncodedString(),
        "responsive": responsive]
    }, willSend: { sent += 1 })
    precondition(sent == 1 && reply["intact"] as? Bool == true)
    let check = try await rpc.call("fixture/check", [:], timeout: 4)
    precondition(check["late"] as? Bool == false)
    print("PASS responsive prompt preparation, exact image and text, stop before enqueue")
  }

  static func unusedDrafts() {
    func openFiles() -> Int {
      (0..<512).filter { fcntl(Int32($0), F_GETFD) >= 0 }.count
    }
    let initial = openFiles()
    let drafts = (0..<40).map { _ in RPC() }
    // Allow Foundation to set up shared resources, but no per-tab pipe.
    precondition(openFiles() < initial + drafts.count)
    drafts.forEach { $0.close() }
    withExtendedLifetime(drafts) { precondition(openFiles() < initial + drafts.count) }
    print("PASS 40 unopened drafts do not allocate pipes")
  }

  static func idleConnections() async throws {
    let pipes = (0..<32).map { _ in Pipe() }
    let clients = pipes.map { _ in RPC() }
    defer {
      clients.forEach { $0.close() }
      for pipe in pipes { try? pipe.fileHandleForWriting.close() }
    }
    var events = [Int](), losses = 0
    for i in clients.indices {
      clients[i].onLoss = { _ in losses += 1 }
      clients[i].onEvent = { _, _, _ in events.append(i) }
      clients[i].startReading(pipes[i].fileHandleForReading, engine: .codex, useRust: i.isMultiple(of: 2))
    }
    // Keep every pipe open and quiet. An unrelated task, timer and a
    // response from the last connection must still make progress.
    try await Task.sleep(for: .milliseconds(100))
    let bytes = await Task.detached { Data("{\"method\":\"awake\"}\n".utf8) }.value
    try pipes[31].fileHandleForWriting.write(contentsOf: bytes)
    for _ in 0..<200 where events.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    precondition(events == [31])
    clients.forEach { $0.close() }
    // Never rely on EOF from the writer to clean up a cancelled reader.
    var open = Set(pipes.indices)
    for _ in 0..<200 where !open.isEmpty {
      try await Task.sleep(for: .milliseconds(5))
      for i in open {
        var byte: UInt8 = 10
        if write(pipes[i].fileHandleForWriting.fileDescriptor, &byte, 1) == -1, errno == EPIPE {
          open.remove(i)
        }
      }
    }
    precondition(open.isEmpty && losses == 0 && events == [31])
    print("PASS 32 idle pipes, independent progress and cancellation without EOF")
  }

  static func orderedOutput(rust: Bool) async throws {
    let rpc = RPC(), pipe = Pipe(), writer = pipe.fileHandleForWriting
    defer { rpc.close(); try? writer.close() }
    var received = [String](), losses = 0
    rpc.onLoss = { _ in losses += 1 }
    rpc.onEvent = { method, params, key in
      if let key { received.append(String(describing: key)) }
      else { received.append(params.str("delta")) }
    }
    rpc.startReading(pipe.fileHandleForReading, engine: .codex, useRust: rust)
    // JSON booleans bridge to 0/1 in Foundation. Neither they nor a
    // malformed server method may complete the local numeric call.
    let page = Data("""
      {"id":true,"result":{"data":[]}}
      {"id":1,"method":false,"result":{"data":[]}}
      {"id":1,"result":{"data":[{"id":"b"},{"id":"a"}],"nextCursor":"more"}}

      """.utf8)
    let first = Task { @MainActor in try writer.write(contentsOf: page) }
    let reply = try await rpc.call("thread/turns/list", [:], timeout: 3)
    try await first.value
    let history = reply["page"] as? HistoryPage
    precondition(history?.ids == ["a", "b"] && history?.next == "more")
    var expected = [String]()
    for i in 0..<40 {
      let text = "\(i) 中🙂" + (i == 19 ? String(repeating: "字", count: 50_000) : "")
      expected.append(text)
      let line = #"{"method":"item/agentMessage/delta","params":{"threadId":"t","turnId":"r","itemId":"i","delta":"\#(text)"}}"#
      let bytes = Data((line + "\r\n").utf8)
      let split = bytes.range(of: Data("🙂".utf8))!.lowerBound + 2
      try writer.write(contentsOf: bytes[..<split])
      try await Task.sleep(for: .milliseconds(1))
      precondition(received.count == i)
      try await Task.detached { try writer.write(contentsOf: bytes[split...]) }.value
      for _ in 0..<200 where received.count <= i { try await Task.sleep(for: .milliseconds(2)) }
      precondition(received == expected)
    }
    try writer.write(contentsOf: Data("{\"method\":\"approval\",\"id\":7}\n{\"method\":\"partial\"}".utf8))
    try writer.close()
    for _ in 0..<200 where losses == 0 { try await Task.sleep(for: .milliseconds(5)) }
    precondition(losses == 1 && received == expected + ["7"])
    print("PASS rust=\(rust) repeated rearm, split UTF-8, multi-buffer delta, request and partial EOF")
  }

  static func userImages(rust: Bool) async throws {
    let bytes = Data(repeating: 9, count: 48 * 1024), text = "原文 e\u{301}🙂\r\n"
    let url = "data:image/png;base64," + bytes.base64EncodedString()
    let image: JSON = ["type": "image", "url": url], body: JSON = ["type": "text", "text": text]
    let gap: JSON = ["type": "image", "url": "data:image/png;base64,"]
    func packet(_ method: String, _ content: [JSON], request: Bool = false) throws -> Data {
      let item: JSON = ["type": "userMessage", "id": "q", "content": content]
      var packet: JSON = ["method": method, "params": ["item": item]]
      if request { packet["id"] = 7 }
      var line = try JSONSerialization.data(withJSONObject: packet)
      line.append(10)
      return line
    }
    var payload = try packet("item/started", [image, image, body])
    payload += try packet("item/started", [body])
    payload += try packet("item/completed", [image, gap, body])
    payload += try packet("item/started", [image], request: true)
    for prepared in [false, true] {
      let rpc = RPC(), pipe = Pipe(), writer = pipe.fileHandleForWriting
      defer { rpc.close(); try? writer.close() }
      var received = [String](), losses = 0
      rpc.onLoss = { _ in losses += 1 }
      rpc.onEvent = { method, params, key in
        precondition(JSONSerialization.isValidJSONObject(params))
        let first = params.obj("item").rows("content").first!
        if first.str("type") == "image" { precondition(first.str("url") == url) }
        received.append(key.map { String(describing: $0) } ?? method)
      }
      if prepared {
        rpc.onUserMessage = { method, params, message in
          precondition(JSONSerialization.isValidJSONObject(params))
          precondition(params.obj("item").rows("content").first?.str("url") == url)
          precondition(message.text.utf8.elementsEqual(text.utf8))
          precondition(message.images == [bytes, method == "item/started" ? bytes : Data()])
          received.append("prepared " + method)
        }
      }
      rpc.startReading(pipe.fileHandleForReading, engine: .codex, useRust: rust)
      try await Task.detached { [payload] in try writer.write(contentsOf: payload) }.value
      try writer.close()
      for _ in 0..<500 where losses == 0 { try await Task.sleep(for: .milliseconds(2)) }
      let prefix = prepared ? "prepared " : ""
      precondition(losses == 1 && received == [prefix + "item/started", "item/started",
        prefix + "item/completed", "7"])
    }
    print("PASS rust=\(rust) ordered image echoes, repeated bytes, raw callbacks and request IDs")
  }

  static func timeoutAndClose() async throws {
    let rpc = RPC(), pipe = Pipe(), writer = pipe.fileHandleForWriting
    defer { try? writer.close() }
    rpc.startReading(pipe.fileHandleForReading, engine: .codex, useRust: false)
    do {
      _ = try await rpc.call("thread/list", [:], timeout: 1)
      preconditionFailure("expected timeout")
    } catch let error as RPCTimeout { precondition(error.method == "thread/list") }
    let answer = Task { @MainActor in
      try writer.write(contentsOf: Data("{\"id\":1,\"result\":{\"n\":1}}\n{\"id\":2,\"result\":{\"n\":2}}\n".utf8))
    }
    let second = try await rpc.call("thread/list", [:], timeout: 3)
    try await answer.value
    precondition(second["n"] as? Int == 2)
    Task { @MainActor in rpc.close(); rpc.close() }
    do {
      _ = try await rpc.call("fixture/wait", [:], timeout: 0)
      preconditionFailure("closed call escaped cancellation")
    } catch is CancellationError {}
    print("PASS timeout, stale response and exactly-once close of a pending call")
  }
}
