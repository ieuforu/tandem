import Darwin
import Foundation

enum Engine: String, CaseIterable, Identifiable, Sendable {
  case codex = "Codex"
  case agy = "Antigravity"
  var id: String { rawValue }
  var command: String { self == .codex ? "codex" : "agy" }
  var transport: String { self == .codex ? "App Server" : "ACP" }
  var icon: String { self == .codex ? "terminal.fill" : "triangle.fill" }
}
struct Session: Identifiable, Sendable {
  var id: String
  var title: String
  var cwd: String
  var updated: Date?
}
struct Snapshot: Sendable {
  var info: String
  var canList: Bool
  var sessions: [Session]?
}
struct Issue: LocalizedError {
  var message: String
  init(_ text: String) { message = text }
  var errorDescription: String? { message }
}
private typealias Object = [String: Any]

// One short-lived stdio connection per operation. Never answer a server request
// with approval, and never start a turn, log in, or request credential values.
struct Bridge {
  static func run(_ engine: Engine, list: Bool) throws -> Snapshot {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let dirs = [home + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
    guard
      let exe = dirs.map({ $0 + "/" + engine.command }).first(
        where: FileManager.default.isExecutableFile)
    else {
      throw Issue("未找到 " + engine.command + "，请先安装官方 CLI。")
    }
    let proc = Process()
    let input = Pipe()
    let output = Pipe()
    proc.executableURL = URL(fileURLWithPath: exe)
    proc.arguments = engine == .codex ? ["app-server"] : ["acp", "--disable-telemetry"]
    proc.currentDirectoryURL = URL(fileURLWithPath: "/")
    var env = ProcessInfo.processInfo.environment.filter {
      ["HOME", "USER", "LANG", "TMPDIR", "LOGNAME", "SHELL", "CODEX_HOME", "XDG_CONFIG_HOME"]
        .contains($0.key)
    }
    env["PATH"] = dirs.joined(separator: ":")
    proc.environment = env
    proc.standardInput = input
    proc.standardOutput = output
    proc.standardError = FileHandle.nullDevice
    try proc.run()
    defer {
      try? input.fileHandleForWriting.close()
      for _ in 0..<20 where proc.isRunning { usleep(10000) }
      if proc.isRunning { proc.terminate() }
    }
    var buffer = Data()
    func send(_ obj: Object) throws {
      var data = try JSONSerialization.data(withJSONObject: obj)
      data.append(10)
      try input.fileHandleForWriting.write(contentsOf: data)
    }
    func call(_ id: Int, _ method: String, _ params: Object) throws -> Object {
      try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
      let deadline = ProcessInfo.processInfo.systemUptime + 12
      let fd = output.fileHandleForReading.fileDescriptor
      var bytes = [UInt8](repeating: 0, count: 32768)
      while ProcessInfo.processInfo.systemUptime < deadline {
        if let end = buffer.firstIndex(of: 10) {
          let line = Data(buffer[..<end])
          buffer.removeSubrange(...end)
          guard let obj = try? JSONSerialization.jsonObject(with: line) as? Object else { continue }
          if obj["method"] != nil {
            if let requestID = obj["id"] {
              try send([
                "jsonrpc": "2.0", "id": requestID,
                "error": ["code": -32601, "message": "Read only"],
              ])
            }
            continue
          }
          guard obj["id"] as? Int == id else { continue }
          if let result = obj["result"] as? Object { return result }
          let code = (obj["error"] as? Object)?["code"] as? Int ?? -1
          throw Issue("请求失败（\(code)）。请检查 CLI 版本和登录状态。")
        }
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        if poll(&event, 1, 150) <= 0 { continue }
        let n = read(fd, &bytes, 32768)
        guard n > 0 else { throw Issue("CLI 已退出，请检查本机登录和配置。") }
        buffer.append(contentsOf: bytes.prefix(n))
        if buffer.count > 32 * 1024 * 1024 { throw Issue("返回数据超过读取上限。") }
      }
      throw Issue("连接超时，请重试。")
    }
    let client = ["name": "tandem", "version": "0.14.0"]
    let codex = engine == .codex
    let initParams: Object =
      codex
      ? ["clientInfo": client, "capabilities": Object()]
      : ["clientInfo": client, "protocolVersion": 1, "clientCapabilities": Object()]
    let result = try call(1, "initialize", initParams)
    if codex { try send(["jsonrpc": "2.0", "method": "initialized"]) }
    let caps = result["agentCapabilities"] as? Object
    let sessions = caps?["sessionCapabilities"] as? Object
    let supported = codex || sessions?["list"] != nil
    let info = codex ? "codex app-server" : "agy acp"
    guard list else { return Snapshot(info: info, canList: supported, sessions: nil) }
    guard supported else { throw Issue("此版本不支持列出会话。") }
    let reply = try call(
      2, codex ? "thread/list" : "session/list",
      codex ? ["limit": 50, "sortKey": "updated_at", "currentAccountOnly": true] : [:])
    return Snapshot(info: info, canList: true, sessions: try parse(engine, reply: reply))
  }
  static func parse(_ engine: Engine, reply: [String: Any]) throws -> [Session] {
    let codex = engine == .codex
    guard let rows = reply[codex ? "data" : "sessions"] as? [Object] else {
      throw Issue("无法识别 CLI 返回的会话列表。")
    }
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let items = rows.prefix(50).compactMap { obj -> Session? in
      guard let id = obj[codex ? "id" : "sessionId"] as? String else { return nil }
      let title =
        ["name", "title", "preview"].compactMap { obj[$0] as? String }.first { !$0.isEmpty }
        ?? "未命名会话"
      var date: Date?
      if let n = obj["updatedAt"] as? NSNumber { date = Date(timeIntervalSince1970: n.doubleValue) }
      if let s = obj["updatedAt"] as? String {
        date = iso.date(from: s) ?? ISO8601DateFormatter().date(from: s)
      }
      return Session(
        id: id, title: String(title.prefix(120)), cwd: obj["cwd"] as? String ?? "", updated: date)
    }
    return items
  }
}
