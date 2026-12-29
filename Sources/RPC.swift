import Foundation
#if canImport(CryptoKit)
  import CryptoKit
#endif
#if canImport(Darwin)
  import Darwin
  import os
#else
  import Glibc
  import Synchronization
#endif

typealias JSON = [String: Any]
extension Dictionary where Key == String, Value == Any {
  func str(_ key: String) -> String { self[key] as? String ?? "" }
  func obj(_ key: String) -> JSON { self[key] as? JSON ?? [:] }
  func rows(_ key: String) -> [JSON] { self[key] as? [JSON] ?? [] }
}

struct RPCTimeout: LocalizedError {
  let method: String
  // True only if we removed the call before the writer claimed it.
  var unsent = false
  var errorDescription: String? { method + " 等待超时，请先检查会话状态。" }
}

// Prepare image echoes on the same detached reader as history pages.
// Keep wire data independent of view IDs and the AppKit thumbnail type.
struct WireUserMessage: Sendable {
  let text: String
  let images: [Data]
  init(_ content: [JSON]) {
    var incomplete = false
    var pics = content.compactMap { entry -> Data? in
      guard entry.str("type") == "image" else { return nil }
      let url = entry.str("url")
      guard url.hasPrefix("data:image/"), let comma = url.firstIndex(of: ","),
        let data = Data(base64Encoded: String(url[url.index(after: comma)...]))
      else { incomplete = true; return nil }
      let png = "data:image/png;base64,"
      if !url.hasPrefix(png) || (data.isEmpty && url != png) { incomplete = true }
      return data
    }
    // A foreign URL or malformed item can shift slot positions. Do not
    // let a mixed batch inherit old images at those uncertain offsets.
    if incomplete, pics.contains(where: { !$0.isEmpty }) { pics.removeAll { $0.isEmpty } }
    text = content.filter { pics.isEmpty || $0.str("type") != "image" }.map {
      $0.str("text").isEmpty ? "[\($0.str("type"))]" : $0.str("text")
    }.joined(separator: "\n")
    images = pics
  }
}

@MainActor final class RPC {
  // Requested before initialize, negotiated afterward. Older Codex builds
  // accept currentAccountOnly as an unknown field and silently ignore it.
  var experimentalSearch = false
  // Older CLIs also ignore includedThreadIds and return the first page.
  // This filter is available on ordinary connections starting in 0.171.
  private(set) var supportsIncludedThreadIDs = false

  // A daemon can report its first client's name (e.g. codex_chatgpt_ios_remote)
  // to every subsequent client. Only normalize the leading daemon product token.
  static func daemonAgent(_ agent: String) -> String {
    let parts = agent.prefix { !$0.isWhitespace }.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 2, !parts[0].isEmpty else { return "" }
    return "tandem/" + parts[1]
  }

  static func supportsScopedSearch(_ userAgent: String) -> Bool {
    cliVersion(userAgent, atLeast: (0, 168, 0))
  }
  static func supportsIncludedThreadIDs(_ userAgent: String) -> Bool {
    cliVersion(userAgent, atLeast: (0, 171, 0))
  }
  private static func cliVersion(_ userAgent: String, atLeast minimum: (Int, Int, Int), stable: Bool = false) -> Bool {
    // The first token identifies the CLI. A trailing "(tandem; …)" is our
    // own client version and must never be used to infer CLI capabilities.
    let token = userAgent.prefix { !$0.isWhitespace }
    guard let v = token.wholeMatch(of: /tandem\/(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[A-Za-z0-9]+(?:[.-][A-Za-z0-9]+)*)?/),
      let major = Int(v.1), let minor = Int(v.2), let patch = Int(v.3) else { return false }
    if stable && v.4 != nil { return false }
    if (major, minor, patch) == minimum { return v.4 == nil }
    return (major, minor, patch) > minimum
  }
  private(set) var process = Process()
  // Restored chats can remain unopened for an entire session. Allocate
  // the two pipes only when launching a child, never for a draft alone.
  private var input: FileHandle?
  private let writes = DispatchQueue(label: "tandem.stdin")
  @MainActor private final class Reply {
    let body: JSON
    init(_ value: JSON) { body = value }
  }
  var images = false
  private var sequence = 0
  private let requests = RPCRequests()
  var hasUnwrittenPrompt: Bool { requests.hasUnwrittenPrompt }
  func withdrawQueuedPrompt() -> Bool {
    guard let id = requests.withdrawQueuedPrompt() else { return false }
    pending.removeValue(forKey: id)?(.failure(Issue("排队已暂停，消息未发送。")))
    return true
  }
  private var reader: Task<Void, Never>?
  isolated deinit { close() }
  private var pending = [Int: (Result<JSON, Error>) -> Void]()
  private var closed = false
  var connected: Bool { !closed && (shared ? socket != nil : process.isRunning) }
  var onEvent: ((String, JSON, Any?) -> Void)?
  // Opt in before starting the reader. Plain text, server requests and
  // clients needing only the original JSON still use onEvent.
  var onUserMessage: ((String, JSON, WireUserMessage) -> Void)?
  #if TANDEM_RUST
    var onDelta: ((CodexWire.Delta) -> Void)?
  #endif
  var onLoss: ((String) -> Void)?

  private var socket: DaemonSocket?
  private(set) var shared = false

  private func connectShared() async throws {
    try await SharedCodexHost.shared.ensureRunning()
    try Task.checkCancellation()
    guard !closed, reader == nil else { throw Issue("连接已关闭或正在使用。") }
    let connection = try await Task.detached(priority: .userInitiated) {
      try DaemonSocket(path: SharedCodexHost.socketPath)
    }.value
    try Task.checkCancellation()
    guard !closed, reader == nil else { throw CancellationError() }
    socket = connection
    shared = true
    let prepareImages = onUserMessage != nil
    reader = Task.detached { [weak self, requests] in
      let readiness = PipeReadiness(connection.handle, closeOnStop: false)
      defer { readiness.stop() }
      var wake = readiness.events.makeAsyncIterator()
      var decoder = DaemonSocket.Decoder()
      var buffer = Data(), bytes = [UInt8](repeating: 0, count: 32768)
      let fd = connection.handle.fileDescriptor
      do {
        while !Task.isCancelled {
          let count = recv(fd, &bytes, bytes.count, Int32(MSG_DONTWAIT))
          if count < 0 && errno == EINTR { continue }
          if count < 0 && (errno == EWOULDBLOCK || errno == EAGAIN) {
            readiness.arm()
            guard await wake.next() != nil else { return }
            continue
          }
          guard count > 0 else { break }
          buffer.append(contentsOf: bytes.prefix(count))
          while let (opcode, payload) = try decoder.next(&buffer) {
            switch opcode {
            case 0, 10: continue
            case 8: throw Issue("Codex 后台服务已关闭连接。")
            case 9: await self?.pong(payload)
            default:
              guard let packet = Self.decode(payload, requests: requests, prepareImages: prepareImages)
              else { throw Issue("Codex 后台服务消息解析失败。") }
              await self?.consume(packet)
            }
          }
        }
      } catch {}
      if !Task.isCancelled { await self?.lost() }
    }
    do {
      try await initialize(.codex)
      #if os(macOS) && !SHARED_SERVER_TEST
        _ = await SharedCodexHost.migration.value
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
      #endif
    }
    catch { close(); throw error }
  }

  private func pong(_ payload: Data) {
    guard !closed, let socket else { return }
    writes.async { [weak self] in
      do { try socket.frame(payload, opcode: 10) }
      catch { Task { @MainActor in self?.lost() } }
    }
  }

  func connect(_ engine: Engine, cwd: String) async throws {
    if engine == .codex && SharedCodexHost.enabled { return try await connectShared() }
    let tool = try await AgentExecutable.locate(engine)
    let child = Process()
    child.executableURL = tool.url
    child.arguments =
      engine == .codex ? ["app-server"] : ["acp", "--disable-telemetry", "--sandbox"]
    child.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
    let inherited = ProcessInfo.processInfo.environment
    child.environment = tool.serverEnvironment(inherited, engine: engine)
    try await launch(child, engine: engine, useRust: inherited["TANDEM_RUST"] != "0")
  }

  // Keep process discovery separate from the stdio handshake. The pipe
  // regression can launch its own offline peer through this same path.
  func launch(_ child: Process, engine: Engine, useRust: Bool) async throws {
    guard !closed, reader == nil, !child.isRunning else { throw Issue("连接已关闭或正在使用。") }
    try Task.checkCancellation()
    let commands = Pipe(), output = Pipe()
    child.standardInput = commands
    child.standardOutput = output
    child.standardError = FileHandle.nullDevice
    // Install before launch so even an exit during shutdown is observed.
    let key = ObjectIdentifier(child)
    child.terminationHandler = { _ in
      Task { @MainActor in RPC.retiring[key] = nil }
    }
    try child.run()
    process = child
    input = commands.fileHandleForWriting
    startReading(output.fileHandleForReading, engine: engine, useRust: useRust)
    try await initialize(engine)
  }

  private func initialize(_ engine: Engine) async throws {
    let client = ["name": "tandem", "version": "0.16.0"]
    let capabilities: JSON = (experimentalSearch || shared) ? ["experimentalApi": true] : [:]
    let params: JSON =
      engine == .codex
      ? ["clientInfo": client, "capabilities": capabilities]
      : ["protocolVersion": 1, "clientInfo": client, "clientCapabilities": JSON()]
    let info: JSON
    do {
      info = try await call("initialize", params)
    } catch {
      // A server that never completed its handshake cannot be reused.
      close()
      throw error
    }
    let userAgent = shared ? Self.daemonAgent(info.str("userAgent")) : info.str("userAgent")
    if shared && !Self.cliVersion(userAgent, atLeast: (0, 180, 0), stable: true) {
      throw Issue("共享接力需要 Codex CLI 0.180.0 或更新的正式版本。")
    }
    supportsIncludedThreadIDs = engine == .codex && Self.supportsIncludedThreadIDs(userAgent)
    experimentalSearch = experimentalSearch && engine == .codex && Self.supportsScopedSearch(userAgent)
    images = info.obj("agentCapabilities").obj("promptCapabilities")["image"] as? Bool == true
    if engine == .codex { send(["method": "initialized"]) }
  }

  func startReading(_ handle: FileHandle, engine: Engine, useRust: Bool) {
    guard !closed, reader == nil else { return }
    let prepareImages = engine == .codex && onUserMessage != nil
    reader = Task.detached { [weak self, requests] in
      let fd = handle.fileDescriptor
      let flags = fcntl(fd, F_GETFL)
      guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else {
        try? handle.close()
        await self?.lost()
        return
      }
      let readiness = PipeReadiness(handle)
      defer { readiness.stop() }
      var wake = readiness.events.makeAsyncIterator()
      #if TANDEM_RUST
        var wire = engine == .codex && useRust ? CodexWire() : nil
      #endif
      var data = Data()
      var bytes = [UInt8](repeating: 0, count: 32768)
      while !Task.isCancelled {
        let count = read(fd, &bytes, 32768)
        if count < 0 && errno == EINTR { continue }
        if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
          readiness.arm()
          guard await wake.next() != nil else { return }
          continue
        }
        guard count > 0 else { break }
        // The saved prefix has no LF. Only this read can complete a line.
        let scanned = data.endIndex
        data.append(contentsOf: bytes.prefix(count))
        if let newline = bytes.prefix(count).lastIndex(of: 10) {
          let last = scanned + newline
          // Never wait for a timer or another read to fill a batch.
          let block = data[...last]
          data.removeSubrange(...last)
          #if TANDEM_RUST
            if let batches = wire?.decode(block) {
              for batch in batches {
                switch batch {
                case .deltas(let deltas): await self?.consume(deltas)
                case .original(let range):
                  if let packet = Self.decode(block[range], requests: requests, prepareImages: prepareImages) {
                    await self?.consume(packet)
                  }
                }
              }
              continue
            }
          #endif
          var start = block.startIndex
          // The read buffer stays local to this task across consume().
          // Include the saved prefix in the first packet without rescanning it.
          for offset in 0...newline where bytes[offset] == 10 {
            let end = scanned + offset
            if let packet = Self.decode(block[start..<end], requests: requests, prepareImages: prepareImages) {
              await self?.consume(packet)
            }
            start = end + 1
          }
        }
        if data.count > 128 * 1024 * 1024 { break }
      }
      if !Task.isCancelled { await self?.lost() }
    }
  }

  #if TANDEM_RUST
    private func consume(_ deltas: [CodexWire.Delta]) {
      for delta in deltas {
        guard !closed else { return }
        if let onDelta {
          onDelta(delta)
        } else {
          // Keep the generic event contract for read-only and other clients.
          onEvent?(delta.method, ["threadId": delta.threadID, "turnId": delta.turnID,
            "itemId": delta.itemID, "delta": delta.text], nil)
        }
      }
    }
  #endif

  private typealias Packet = (value: JSON, user: WireUserMessage?)
  nonisolated private static func decode(_ line: Data, requests: RPCRequests, prepareImages: Bool)
    -> sending Packet?
  {
    guard var packet = WireJSON.object(line) else { return nil }
    var user: WireUserMessage?
    // Foundation can leave a non-ASCII delta backed by NSString. Materialize
    // UTF-8 in the detached reader, before Chat appends on the main actor.
    // Mutating a local String alone doesn't update the bridged dictionaries.
    let method = packet["method"] as? String
    if let method,
      method == "item/agentMessage/delta" || method == "item/commandExecution/outputDelta"
        || method == "item/plan/delta",
      var params = packet["params"] as? JSON, var text = params["delta"] as? String,
      !text.isContiguousUTF8
    {
      text.makeContiguousUTF8()
      params["delta"] = text
      packet["params"] = params
    } else if method == "item/completed" || method == "item/started",
      var params = packet["params"] as? JSON, var item = params["item"] as? JSON
    {
      // Prepare bytes before Chat compares a final reply or joins stdout.
      // Keep missing, null and explicitly empty fields distinct.
      let field: String?
      switch item["type"] as? String {
      case "commandExecution": field = "aggregatedOutput"
      case "agentMessage": field = "text"
      case "userMessage" where prepareImages && packet["id"] == nil:
        field = nil
        let content = item.rows("content")
        if content.contains(where: { $0.str("type") == "image" }) { user = WireUserMessage(content) }
      default: field = nil
      }
      if let field, var output = item[field] as? String, !output.isContiguousUTF8 {
        output.makeContiguousUTF8()
        item[field] = output
        params["item"] = item
        packet["params"] = params
      }
    }
    if let id = WireJSON.replyID(packet), requests.isPage(id),
      let result = packet["result"] as? JSON,
      let turns = result["data"] as? [JSON]
    {
      // A malformed cursor must not turn an earlier page into the end
      // of history. Deliver the reply ID so HistoryPage.read fails now
      // and leaves the existing conversation and cursor available to retry.
      let cursor = result["nextCursor"]
      guard cursor == nil || cursor is NSNull || cursor is String else {
        packet["result"] = nil
        return (packet, nil)
      }
      // Expand large attachments and command results off the main actor.
      var page = HistoryPage(Array(turns.reversed()))
      page.next = cursor as? String ?? ""
      packet["result"] = ["page": page] as JSON
    }
    return (packet, user)
  }
  private func consume(_ packet: sending Packet) {
    guard !closed else { return }
    let value = packet.value
    if let method = value["method"] as? String {
      if method == "thread/started" {
        trackWriter(value.obj("params").obj("thread").str("id"))
      }
      if let user = packet.user, let onUserMessage {
        onUserMessage(method, value.obj("params"), user)
      } else {
        onEvent?(method, value.obj("params"), value["id"])
      }
      return
    }
    guard let id = WireJSON.replyID(value), let callback = pending.removeValue(forKey: id) else {
      return
    }
    if let error = value["error"] as? JSON {
      callback(.failure(Issue(String(error.str("message").prefix(600)))))
    } else {
      callback(.success(value.obj("result")))
    }
  }
  func send(_ payload: JSON) {
    // A reply to a server request can share its id with a local call.
    guard !closed, let data = try? Self.encode(payload) else { return }
    enqueue(data, request: nil)
  }
  nonisolated private static func encode(_ payload: JSON) throws -> Data {
    var obj = payload
    obj["jsonrpc"] = "2.0"
    var data = try JSONSerialization.data(withJSONObject: obj, options: .withoutEscapingSlashes)
    data.append(10)
    return data
  }
  private func enqueue(_ data: Data, request: Int?, didWrite: (@MainActor @Sendable () -> Void)? = nil) {
    guard !closed, socket != nil || input != nil else { return }
    writes.async { [weak self, data, requests, socket, input] in
      guard requests.claim(request) else { return }
      do {
        if let socket { try socket.frame(data.dropLast()) }
        else if let input { try input.write(contentsOf: data) }
        if let didWrite, let request, requests.wrotePrompt(request) {
          Task { @MainActor [weak self] in if self?.closed == false { didWrite() } }
        }
      } catch { Task { @MainActor in self?.lost() } }
    }
  }
  func call(_ method: String, _ params: JSON, timeout: Int = 45) async throws -> JSON {
    guard !closed else { throw Issue("连接已断开，请返回后重试。") }
    // Last synchronous check: another tab can retire during CLI startup.
    // Never delay or replay a write past the caller's final validation.
    if method == "thread/resume" || method == "thread/archive" || method == "thread/unarchive" {
      let thread = params.str("threadId")
      guard !Self.isRetiring(thread) else { throw Issue("旧连接仍在退出，请稍后重试。") }
      // Resume can acquire the writer even if its reply never arrives.
      if method == "thread/resume" { trackWriter(thread) }
    }
    sequence += 1
    let id = sequence
    let data = try Self.encode(["id": id, "method": method, "params": params])
    return try await submit(data, id: id, method: method, timeout: timeout)
  }
  // Build the entire outgoing prompt, including base64 and JSON, outside
  // the UI actor. Only the final bytes cross back. Check the submission
  // ticket after that suspension, before publishing a prompt or writing.
  func call(_ method: String, timeout: Int, prepare: @escaping @Sendable () -> JSON,
    willSend: () throws -> Void, didWrite: (@MainActor @Sendable () -> Void)? = nil,
    withdrawablePrompt: Bool = false) async throws -> JSON {
    guard !closed else { throw Issue("连接已断开，请返回后重试。") }
    sequence += 1
    let id = sequence
    let data = try await Task.detached(priority: .userInitiated) {
      try Self.encode(["id": id, "method": method, "params": prepare()])
    }.value
    try Task.checkCancellation()
    return try await submit(data, id: id, method: method, timeout: timeout, didWrite: didWrite,
      willSend: willSend, withdrawablePrompt: withdrawablePrompt)
  }
  // A superseded history read can be abandoned on a shared connection.
  // Writes (including prompts) need their original acknowledgement even
  // if the caller's task is cancelled after submission.
  private static let historyReads: Set<String> = [
    "thread/turns/list", "thread/read", "thread/list", "thread/search",
  ]
  private func submit(_ data: Data, id: Int, method: String, timeout: Int,
    didWrite: (@MainActor @Sendable () -> Void)? = nil, willSend: () throws -> Void = {},
    withdrawablePrompt: Bool = false) async throws -> JSON {
    guard !closed else { throw Issue("连接已断开，请返回后重试。") }
    let canCancel = Self.historyReads.contains(method)
    if canCancel {
      try Task.checkCancellation()
      requests.add(id, page: method == "thread/turns/list", prompt: didWrite != nil)
    }
    let reply = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Reply, Error>) in
        do {
          guard !closed else { throw Issue("连接已断开，请返回后重试。") }
          try willSend()
        } catch {
          if canCancel { _ = requests.finish(id) }
          continuation.resume(throwing: error)
          return
        }
        if !canCancel {
          // Keep validation, registration and callback installation on the same actor turn.
          requests.add(id, page: false, prompt: didWrite != nil, withdrawablePrompt: withdrawablePrompt)
        }
        let timer = Task { [weak self] in
          guard timeout > 0 else { return }
          do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
          self?.pending.removeValue(forKey: id)?(.failure(RPCTimeout(method: method)))
        }
        pending[id] = { [weak self, requests] result in
          let phase = requests.finish(id)
          timer.cancel()
          // A reply or timeout can reach this actor before the cancellation
          // callback, even though the task has already abandoned the read.
          if phase == .cancelled { continuation.resume(throwing: CancellationError()); return }
          switch result {
          case .success(let json):
            if method == "thread/start" || method == "thread/resume" {
              self?.trackWriter(json.obj("thread").str("id"))
            }
            continuation.resume(returning: Reply(json))
          case .failure(var timeout as RPCTimeout):
            timeout.unsent = phase == .queued
            continuation.resume(throwing: timeout)
          case .failure(let error): continuation.resume(throwing: error)
          }
        }
        enqueue(data, request: id, didWrite: didWrite)
      }
    } onCancel: { [weak self, requests] in
      guard canCancel else { return }
      // Withdraw synchronously before a blocked writer can claim the call.
      // A claimed packet must finish, but its caller need not await a reply.
      requests.cancel(id)
      Task { @MainActor in
        self?.pending.removeValue(forKey: id)?(.failure(CancellationError()))
      }
    }
    return reply.body
  }
  func lost() {
    guard !closed else { return }
    let notify = onLoss
    close()
    notify?(shared ? "共享 Codex 连接已中断。" : "CLI 连接已中断。")
  }

  // A transport may resume more than one thread. Read-only clients never
  // enter this table. An exiting child outlives its tab and RPC object.
  private var writers = Set<String>()
  private static var retiring = [ObjectIdentifier: (threads: Set<String>, child: Process)]()

  private func trackWriter(_ id: String) {
    if !id.isEmpty { writers.insert(id) }
  }

  private static func isRetiring(_ thread: String) -> Bool {
    retiring.values.contains { $0.threads.contains(thread) && $0.child.isRunning }
  }

  static func waitForExit(of thread: String) async throws {
    let deadline = ContinuousClock.now + .seconds(2)
    while isRetiring(thread) {
      guard ContinuousClock.now < deadline else { throw Issue("旧连接仍在退出，请稍后重试。") }
      try await Task.sleep(for: .milliseconds(20))
    }
    try Task.checkCancellation()
  }

  func close() {
    guard !closed else { return }
    closed = true
    let child = process
    if !shared && !writers.isEmpty && child.isRunning {
      Self.retiring[ObjectIdentifier(child)] = (writers, child)
    }
    // Publish retirement before invoking any callbacks or resuming callers.
    onLoss = nil
    onEvent = nil
    onUserMessage = nil
    #if TANDEM_RUST
      onDelta = nil
    #endif
    requests.close()
    socket?.disconnect()
    socket = nil
    reader?.cancel()
    reader = nil
    let callbacks = pending
    pending.removeAll()
    for cb in callbacks.values { cb(.failure(CancellationError())) }
    if let file = input {
      input = nil
      writes.async { try? file.close() }
    }
    guard child.isRunning else { return }
    DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
      if child.isRunning { child.terminate() }
    }
  }
}

// The writer must check a call immediately before starting its write.
// A large attachment can block stdin past the next call's timeout. Once
// a line is being written we must finish it to preserve JSON framing.
private final class RPCRequests: Sendable {
  enum Phase: Sendable { case queued, claimed, cancelled }
  private struct Request: Sendable {
    let page: Bool
    let withdrawablePrompt: Bool
    var phase = Phase.queued
  }
  private struct State: Sendable {
    var requests = [Int: Request]()
    var prompt: Int?
    var closed = false
  }
  #if canImport(Darwin)
    private let state = OSAllocatedUnfairLock(initialState: State())
  #else
    private let state = Mutex(State())
  #endif

  func add(_ id: Int, page: Bool, prompt: Bool, withdrawablePrompt: Bool = false) {
    state.withLock {
      $0.requests[id] = Request(page: page, withdrawablePrompt: withdrawablePrompt)
      if prompt { $0.prompt = id }
    }
  }
  // A claimed request may be stalled halfway through a large image. Keep
  // its draft until the writer completes the entire newline-framed packet.
  var hasUnwrittenPrompt: Bool { state.withLock { $0.prompt != nil } }
  func withdrawQueuedPrompt() -> Int? {
    state.withLock {
      guard !$0.closed, let id = $0.prompt, let request = $0.requests[id],
        request.withdrawablePrompt, request.phase == .queued else { return nil }
      $0.requests.removeValue(forKey: id)
      $0.prompt = nil
      return id
    }
  }
  func wrotePrompt(_ id: Int) -> Bool {
    state.withLock {
      guard !$0.closed, $0.prompt == id else { return false }
      $0.prompt = nil
      return true
    }
  }
  func claim(_ id: Int?) -> Bool {
    state.withLock {
      guard !$0.closed else { return false }
      guard let id else { return true }
      guard $0.requests[id]?.phase == .queued else { return false }
      $0.requests[id]?.phase = .claimed
      return true
    }
  }
  func cancel(_ id: Int) {
    state.withLock { $0.requests[id]?.phase = .cancelled }
  }
  func isPage(_ id: Int) -> Bool {
    state.withLock {
      guard let request = $0.requests[id] else { return false }
      return request.page && request.phase != .cancelled
    }
  }
  func finish(_ id: Int) -> Phase? { state.withLock { $0.requests.removeValue(forKey: id)?.phase } }
  func close() { state.withLock { $0.closed = true } }
}

// An idle app-server must not occupy one of Swift's cooperative workers.
// Drain nonblocking reads in order, rearming only when the pipe runs dry.
// Only the serial dispatch queue touches "armed" and the suspend count.
private final class PipeReadiness: @unchecked Sendable {
  let events: AsyncStream<Void>
  private static let queue = DispatchQueue(label: "tandem.stdout", qos: .userInitiated)
  private let source: DispatchSourceRead
  private var armed = false

  init(_ handle: FileHandle, closeOnStop: Bool = true) {
    let (events, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    self.events = events
    source = DispatchSource.makeReadSource(fileDescriptor: handle.fileDescriptor, queue: Self.queue)
    source.setEventHandler { [weak self] in
      guard let self, self.armed, !self.source.isCancelled else { return }
      self.source.suspend()
      self.armed = false
      signal.yield()
    }
    // Keep the descriptor alive until the source is fully unregistered.
    source.setCancelHandler {
      if closeOnStop { try? handle.close() }
      signal.finish()
    }
  }
  func arm() {
    Self.queue.async {
      guard !self.armed, !self.source.isCancelled else { return }
      self.armed = true
      self.source.resume()
    }
  }
  func stop() {
    Self.queue.async {
      self.source.cancel()
      if !self.armed { self.source.resume() }
    }
  }
}

// The control socket speaks RFC 6455, including the HTTP upgrade. The CLI's
// app-server proxy just forwards bytes, it is not a JSON-lines adapter.
final class DaemonSocket: Sendable {
  let handle: FileHandle
  static let limit = 64 * 1024 * 1024
  private static let invalid = Issue("Codex 后台服务返回了无效的 WebSocket 数据。")

  init(path: String) throws {
    var local = sockaddr_un()
    local.sun_family = sa_family_t(AF_UNIX)
    guard path.hasPrefix("/"), !path.utf8.contains(0),
      path.utf8.count < MemoryLayout.size(ofValue: local.sun_path) else {
      throw Issue("CODEX_HOME 的本机套接字路径无效或过长。")
    }
    withUnsafeMutableBytes(of: &local.sun_path) { $0.copyBytes(from: path.utf8) }
    #if canImport(Darwin)
      local.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
      let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    #else
      let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
    #endif
    guard fd >= 0 else { throw Issue("无法创建本机连接。") }
    handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    let size = socklen_t(MemoryLayout<timeval>.size)
    guard setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size) == 0,
      setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0 else { throw Self.invalid }
    let status = withUnsafePointer(to: &local) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard status == 0 else { throw Issue("无法连接 Codex 官方后台服务，请检查 daemon 是否在运行。") }
    #if canImport(Darwin)
      var uid = uid_t(), gid = gid_t(), one: Int32 = 1
      guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(),
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0
      else { throw Issue("无法验证 Codex 后台服务的用户身份。") }
    #endif
    let key = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
    let request = "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n"
      + "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: \(key)\r\n\r\n"
    try write(Data(request.utf8))
    var header = [UInt8]()
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !header.suffix(4).elementsEqual([13, 10, 13, 10]) {
      var byte: UInt8 = 0
      guard header.count < 16384, ContinuousClock.now < deadline, recv(fd, &byte, 1, 0) == 1 else {
        throw Issue("Codex 后台服务握手失败。")
      }
      header.append(byte)
    }
    let lines = String(decoding: header, as: UTF8.self).components(separatedBy: "\r\n")
    func field(_ name: String) -> String? {
      lines.first(where: { $0.lowercased().hasPrefix(name + ":") })?
        .dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces)
    }
    guard lines[0].hasPrefix("HTTP/1.1 101 "), field("upgrade")?.lowercased() == "websocket",
      field("connection")?.lowercased() == "upgrade",
      field("sec-websocket-accept") == (try Self.accept(key)) else { throw Self.invalid }
  }

  private static func accept(_ key: String) throws -> String {
    let data = Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
    #if canImport(CryptoKit)
      return Data(Insecure.SHA1.hash(data: data)).base64EncodedString()
    #else
      // Linux headless tests have no CryptoKit.
      let digest = Process(), input = Pipe(), output = Pipe()
      digest.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
      digest.arguments = ["dgst", "-sha1", "-binary"]
      digest.standardInput = input
      digest.standardOutput = output
      try digest.run()
      try input.fileHandleForWriting.write(contentsOf: data)
      try input.fileHandleForWriting.close()
      digest.waitUntilExit()
      guard digest.terminationStatus == 0 else { throw invalid }
      return output.fileHandleForReading.readDataToEndOfFile().base64EncodedString()
    #endif
  }

  func disconnect() { _ = shutdown(handle.fileDescriptor, Int32(SHUT_RDWR)) }

  private func write(_ data: Data) throws {
    try data.withUnsafeBytes { bytes in
      var sent = 0
      while sent < bytes.count {
        #if canImport(Darwin)
          let flags: Int32 = 0
        #else
          let flags = Int32(MSG_NOSIGNAL)
        #endif
        let n = send(handle.fileDescriptor, bytes.baseAddress!.advanced(by: sent), bytes.count - sent, flags)
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { throw Issue("Codex 连接已断开。") }
        sent += n
      }
    }
  }

  // Invoked exclusively on the RPC's ordered write queue.
  func frame(_ data: Data, opcode: UInt8 = 1) throws {
    guard data.count <= Self.limit else { throw Issue("消息过大。") }
    var bytes = Data([0x80 | opcode])
    if data.count < 126 { bytes.append(0x80 | UInt8(data.count)) }
    else if data.count <= 65535 {
      bytes.append(0xfe)
      withUnsafeBytes(of: UInt16(data.count).bigEndian) { bytes.append(contentsOf: $0) }
    } else {
      bytes.append(0xff)
      withUnsafeBytes(of: UInt64(data.count).bigEndian) { bytes.append(contentsOf: $0) }
    }
    let mask = (0..<4).map { _ in UInt8.random(in: 0...255) }
    bytes.append(contentsOf: mask)
    let offset = bytes.count
    bytes.append(data)
    bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
      for i in 0..<data.count { raw[offset + i] ^= mask[i & 3] }
    }
    try write(bytes)
  }

  struct Decoder {
    private var fragment: Data?
    mutating func next(_ buffer: inout Data) throws -> (UInt8, Data)? {
      guard buffer.count >= 2 else { return nil }
      let start = buffer.startIndex
      let first = buffer[start], second = buffer[start + 1]
      let opcode = first & 15, fin = first & 0x80 != 0
      guard first & 0x70 == 0, second & 0x80 == 0, [0,1,2,8,9,10].contains(opcode),
        opcode < 8 || (fin && second <= 125) else { throw invalid }
      let extra = second == 126 ? 2 : second == 127 ? 8 : 0
      let offset = start + 2 + extra
      guard buffer.endIndex >= offset else { return nil }
      let length = extra == 0 ? UInt64(second) :
        buffer[(start + 2)..<offset].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
      guard length <= limit, opcode >= 8 || Int(length) <= limit - (fragment?.count ?? 0) else {
        throw invalid
      }
      let end = offset + Int(length)
      guard buffer.endIndex >= end else { return nil }
      let payload = buffer[offset..<end]
      buffer.removeFirst(end - start)
      if opcode >= 8 { return (opcode, payload) }
      guard (opcode == 0) == (fragment != nil) else { throw invalid }
      if opcode != 0 && fin { return (opcode, payload) }
      if fragment == nil { fragment = Data() }
      fragment!.append(payload)
      guard fin else { return (0, Data()) }
      defer { fragment = nil }
      return (1, fragment!)
    }
  }
}
