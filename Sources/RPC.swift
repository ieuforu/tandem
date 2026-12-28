import Foundation
#if canImport(Darwin)
  import CFNetwork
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

  static func supportsScopedSearch(_ userAgent: String) -> Bool {
    cliVersion(userAgent, atLeast: (0, 168, 0))
  }
  static func supportsIncludedThreadIDs(_ userAgent: String) -> Bool {
    cliVersion(userAgent, atLeast: (0, 171, 0))
  }
  private static func cliVersion(_ userAgent: String, atLeast minimum: (Int, Int, Int)) -> Bool {
    // The first token identifies the CLI. A trailing "(tandem; …)" is our
    // own client version and must never be used to infer CLI capabilities.
    let token = userAgent.prefix { !$0.isWhitespace }
    guard let v = token.wholeMatch(of: /tandem\/(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[A-Za-z0-9]+(?:[.-][A-Za-z0-9]+)*)?/),
      let major = Int(v.1), let minor = Int(v.2), let patch = Int(v.3) else { return false }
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
  private var reader: Task<Void, Never>?
  isolated deinit { close() }
  private var pending = [Int: (Result<JSON, Error>) -> Void]()
  private var closed = false
  var connected: Bool { !closed && process.isRunning }
  var onEvent: ((String, JSON, Any?) -> Void)?
  // Opt in before starting the reader. Plain text, server requests and
  // clients needing only the original JSON still use onEvent.
  var onUserMessage: ((String, JSON, WireUserMessage) -> Void)?
  #if TANDEM_RUST
    var onDelta: ((CodexWire.Delta) -> Void)?
  #endif
  var onLoss: ((String) -> Void)?

  func connect(_ engine: Engine, cwd: String) async throws {
    let tool = try await AgentExecutable.locate(engine)
    let child = Process()
    child.executableURL = tool.url
    child.arguments =
      engine == .codex ? ["app-server"] : ["acp", "--disable-telemetry", "--sandbox"]
    child.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
    var env = ProcessInfo.processInfo.environment.filter {
      ["HOME", "USER", "LANG", "TMPDIR", "LOGNAME", "SHELL", "CODEX_HOME", "XDG_CONFIG_HOME"]
        .contains($0.key)
    }
    env["PATH"] = tool.path
    // Finder-launched apps may not inherit a shell's proxy variables.
    #if canImport(CFNetwork)
      let system = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? JSON ?? [:]
    #else
      let system = JSON()
    #endif
    let inherited = ProcessInfo.processInfo.environment
    for name in ["HTTP", "HTTPS"] {
      let key = name + "_PROXY"
      if let value = inherited[key] ?? inherited[key.lowercased()] {
        env[key] = value
      } else if system[name + "Enable"] as? Int == 1,
        let host = system[name + "Proxy"] as? String,
        ["localhost", "127.0.0.1"].contains(host), let port = system[name + "Port"] as? Int
      {
        env[key] = "http://" + host + ":" + String(port)
      }
    }
    env["NO_PROXY"] = inherited["NO_PROXY"] ?? "localhost,127.0.0.1,::1"
    child.environment = env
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
    let client = ["name": "tandem", "version": "0.16.0"]
    let capabilities: JSON = experimentalSearch ? ["experimentalApi": true] : [:]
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
    let userAgent = info.str("userAgent")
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
    guard !closed, let handle = input else { return }
    writes.async { [weak self, data, requests] in
      guard requests.claim(request) else { return }
      do {
        try handle.write(contentsOf: data)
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
    willSend: () throws -> Void, didWrite: (@MainActor @Sendable () -> Void)? = nil) async throws -> JSON {
    guard !closed else { throw Issue("连接已断开，请返回后重试。") }
    sequence += 1
    let id = sequence
    let data = try await Task.detached(priority: .userInitiated) {
      try Self.encode(["id": id, "method": method, "params": prepare()])
    }.value
    try Task.checkCancellation()
    guard !closed else { throw Issue("连接已断开，请返回后重试。") }
    try willSend()
    return try await submit(data, id: id, method: method, timeout: timeout, didWrite: didWrite)
  }
  // A superseded history read can be abandoned on a shared connection.
  // Writes (including prompts) need their original acknowledgement even
  // if the caller's task is cancelled after submission.
  private static let historyReads: Set<String> = [
    "thread/turns/list", "thread/read", "thread/list", "thread/search",
  ]
  private func submit(_ data: Data, id: Int, method: String, timeout: Int,
    didWrite: (@MainActor @Sendable () -> Void)? = nil) async throws -> JSON {
    guard !closed else { throw Issue("连接已断开，请返回后重试。") }
    let canCancel = Self.historyReads.contains(method)
    if canCancel { try Task.checkCancellation() }
    requests.add(id, page: method == "thread/turns/list", prompt: didWrite != nil)
    let reply = try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Reply, Error>) in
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
    notify?("CLI 连接已中断。")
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
    if !writers.isEmpty && child.isRunning {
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

  func add(_ id: Int, page: Bool, prompt: Bool) {
    state.withLock {
      $0.requests[id] = Request(page: page)
      if prompt { $0.prompt = id }
    }
  }
  // A claimed request may be stalled halfway through a large image. Keep
  // its draft until the writer completes the entire newline-framed packet.
  var hasUnwrittenPrompt: Bool { state.withLock { $0.prompt != nil } }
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

  init(_ handle: FileHandle) {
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
      try? handle.close()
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
