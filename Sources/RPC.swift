import CFNetwork
import Foundation
import os

typealias JSON = [String: Any]
extension Dictionary where Key == String, Value == Any {
  func str(_ key: String) -> String { self[key] as? String ?? "" }
  func obj(_ key: String) -> JSON { self[key] as? JSON ?? [:] }
  func rows(_ key: String) -> [JSON] { self[key] as? [JSON] ?? [] }
}

struct RPCTimeout: LocalizedError {
  let method: String
  var errorDescription: String? { method + " 等待超时，请先检查会话状态。" }
}

@MainActor final class RPC {
  // Requested before initialize, negotiated afterward. Older Codex builds
  // accept currentAccountOnly as an unknown field and silently ignore it.
  var experimentalSearch = false
  static func supportsScopedSearch(_ userAgent: String) -> Bool {
    // The first token identifies the CLI. A trailing "(tandem; …)" is our
    // own client version and must never be used to authorize search.
    let token = userAgent.prefix { !$0.isWhitespace }
    guard let v = token.wholeMatch(of: /tandem\/(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[A-Za-z0-9]+(?:[.-][A-Za-z0-9]+)*)?/),
      let major = Int(v.1), let minor = Int(v.2), let patch = Int(v.3) else { return false }
    if (major, minor, patch) == (0, 168, 0) { return v.4 == nil }
    return (major, minor, patch) > (0, 168, 0)
  }
  let process = Process()
  private let input = Pipe(), output = Pipe()
  private let writes = DispatchQueue(label: "tandem.stdin")
  @MainActor private final class Reply {
    let body: JSON
    init(_ value: JSON) { body = value }
  }
  var images = false
  private var sequence = 0
  private let pageIDs = OSAllocatedUnfairLock(initialState: Set<Int>())
  private var pending = [Int: (Result<JSON, Error>) -> Void]()
  private var closed = false
  var connected: Bool { !closed && process.isRunning }
  var onEvent: ((String, JSON, Any?) -> Void)?
  #if TANDEM_RUST
    var onDelta: ((CodexWire.Delta) -> Void)?
  #endif
  var onLoss: ((String) -> Void)?

  func connect(_ engine: Engine, cwd: String) async throws {
    let home = NSHomeDirectory()
    let dirs = [
      home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin",
      "/sbin",
    ]
    guard
      let exe = dirs.map({ $0 + "/" + engine.command }).first(
        where: FileManager.default.isExecutableFile)
    else { throw Issue("缺少 " + engine.command) }
    process.executableURL = URL(fileURLWithPath: exe)
    process.arguments =
      engine == .codex ? ["app-server"] : ["acp", "--disable-telemetry", "--sandbox"]
    process.currentDirectoryURL = URL(fileURLWithPath: cwd)
    var env = ProcessInfo.processInfo.environment.filter {
      ["HOME", "USER", "LANG", "TMPDIR", "LOGNAME", "SHELL", "CODEX_HOME", "XDG_CONFIG_HOME"]
        .contains($0.key)
    }
    env["PATH"] = dirs.joined(separator: ":")
    // Finder-launched apps may not inherit a shell's proxy variables.
    let system = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? JSON ?? [:]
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
    process.environment = env
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    startReading(output.fileHandleForReading, engine: engine, useRust: inherited["TANDEM_RUST"] != "0")
    let client = ["name": "tandem", "version": "0.16.0"]
    let capabilities: JSON = experimentalSearch ? ["experimentalApi": true] : [:]
    let params: JSON =
      engine == .codex
      ? ["clientInfo": client, "capabilities": capabilities]
      : ["protocolVersion": 1, "clientInfo": client, "clientCapabilities": JSON()]
    let info = try await call("initialize", params)
    if experimentalSearch {
      experimentalSearch = engine == .codex && Self.supportsScopedSearch(info.str("userAgent"))
    }
    images = info.obj("agentCapabilities").obj("promptCapabilities")["image"] as? Bool == true
    if engine == .codex { send(["method": "initialized"]) }
  }

  func startReading(_ handle: FileHandle, engine: Engine, useRust: Bool) {
    Task.detached { [weak self, pageIDs] in
      #if TANDEM_RUST
        var wire = engine == .codex && useRust ? CodexWire() : nil
      #endif
      var data = Data()
      var bytes = [UInt8](repeating: 0, count: 32768)
      while true {
        let count = Darwin.read(handle.fileDescriptor, &bytes, 32768)
        if count < 0 && errno == EINTR { continue }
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
                  if let packet = Self.decode(block[range], pageIDs: pageIDs) {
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
            if let packet = Self.decode(block[start..<end], pageIDs: pageIDs) {
              await self?.consume(packet)
            }
            start = end + 1
          }
        }
        if data.count > 128 * 1024 * 1024 { break }
      }
      await self?.lost()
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

  nonisolated private static func decode(_ line: Data, pageIDs: OSAllocatedUnfairLock<Set<Int>>)
    -> sending JSON?
  {
    guard var packet = WireJSON.object(line) else { return nil }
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
      default: field = nil
      }
      if let field, var output = item[field] as? String, !output.isContiguousUTF8 {
        output.makeContiguousUTF8()
        item[field] = output
        params["item"] = item
        packet["params"] = params
      }
    }
    if let id = packet["id"] as? Int, packet["method"] == nil,
      pageIDs.withLock({ $0.contains(id) }), let result = packet["result"] as? JSON,
      let turns = result["data"] as? [JSON]
    {
      // A malformed cursor must not turn an earlier page into the end
      // of history. Deliver the reply ID so HistoryPage.read fails now
      // and leaves the existing conversation and cursor available to retry.
      let cursor = result["nextCursor"]
      guard cursor == nil || cursor is NSNull || cursor is String else {
        packet["result"] = nil
        return packet
      }
      // Expand large attachments and command results off the main actor.
      var page = HistoryPage(Array(turns.reversed()))
      page.next = cursor as? String ?? ""
      packet["result"] = ["page": page] as JSON
    }
    return packet
  }
  private func consume(_ value: sending JSON) {
    guard !closed else { return }
    if let method = value["method"] as? String {
      onEvent?(method, value.obj("params"), value["id"])
      return
    }
    guard let id = value["id"] as? Int, let callback = pending.removeValue(forKey: id) else {
      return
    }
    if let error = value["error"] as? JSON {
      callback(.failure(Issue(String(error.str("message").prefix(600)))))
    } else {
      callback(.success(value.obj("result")))
    }
  }
  func send(_ payload: JSON) {
    var obj = payload
    obj["jsonrpc"] = "2.0"
    guard !closed, var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
    data.append(10)
    let handle = input.fileHandleForWriting
    writes.async { [weak self, data] in
      do { try handle.write(contentsOf: data) } catch { Task { @MainActor in self?.lost() } }
    }
  }
  func call(_ method: String, _ params: JSON, timeout: Int = 45) async throws -> JSON {
    guard !closed else { throw Issue("连接已断开，请返回后重试。") }
    sequence += 1
    let id = sequence
    if method == "thread/turns/list" { pageIDs.withLock { _ = $0.insert(id) } }
    defer { pageIDs.withLock { _ = $0.remove(id) } }
    let reply = try await withCheckedThrowingContinuation {
      (continuation: CheckedContinuation<Reply, Error>) in
      let timer = Task { [weak self] in
        guard timeout > 0 else { return }
        do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
        self?.pending.removeValue(forKey: id)?(.failure(RPCTimeout(method: method)))
      }
      pending[id] = { result in
        timer.cancel()
        switch result {
        case .success(let json): continuation.resume(returning: Reply(json))
        case .failure(let error): continuation.resume(throwing: error)
        }
      }
      send(["id": id, "method": method, "params": params])
    }
    return reply.body
  }
  func lost() {
    guard !closed else { return }
    onLoss?("CLI 连接已中断。")
    close()
  }
  func close() {
    guard !closed else { return }
    closed = true
    let callbacks = pending
    pending.removeAll()
    for cb in callbacks.values { cb(.failure(CancellationError())) }
    let file = input.fileHandleForWriting
    writes.async { try? file.close() }
    let child = process
    DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
      if child.isRunning { child.terminate() }
    }
  }
}
