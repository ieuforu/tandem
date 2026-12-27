import Foundation
#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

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
          guard let obj = WireJSON.object(line) else { continue }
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
    let client = ["name": "tandem", "version": "0.16.0"]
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

// Foundation can consume a field's leading U+FEFF as a file signature,
// including at the start of an unescaped run after e.g. "\n". Protect
// each actual scalar with one extra ASCII space. Removing exactly that
// space is reversible even for repeated markers and existing spaces.
enum WireJSON {
  private enum Markers { case firstHalf, secondHalf, multiple }

  static func object(_ line: Data) -> [String: Any]? {
    guard let protected = protect(line) else {
      return try? JSONSerialization.jsonObject(with: line) as? [String: Any]
    }
    guard var object = try? JSONSerialization.jsonObject(with: protected.data) as? [String: Any]
    else { return nil }
    // Only short-circuit after finding the one protected scalar. For
    // other locations, copy the changed branch. Never miss a second marker.
    if protected.markers != .multiple && (restoreLeading(&object, "params", "delta")
      || restoreLeading(&object, "result", "nextCursor")) { return object }
    return restore(object, markers: protected.markers) as? [String: Any] ?? object
  }

  private static func restoreLeading(_ object: inout [String: Any], _ group: String, _ key: String)
    -> Bool
  {
    guard var fields = object[group] as? [String: Any], var text = fields[key] as? String,
      let original = text.withUTF8({ bytes -> String? in
        guard bytes.count >= 4, bytes[0] == 0x20, bytes[1] == 0xef, bytes[2] == 0xbb,
          bytes[3] == 0xbf else { return nil }
        return String(validating: UnsafeBufferPointer(rebasing: bytes[1...]), as: UTF8.self)
      })
    else { return false }
    fields[key] = original
    object[group] = fields
    return true
  }

  // Bypass escape processing for ordinary input. Compare
  // three bytes at each possible offset, including across vector edges.
  // A zero lane means either EF BB BF or the beginning of "\\u[Ff]".
  private static func candidate(_ raw: UnsafeRawBufferPointer) -> Int? {
    guard raw.count >= 3, let p = raw.baseAddress,
      (memchr(p, 0xef, raw.count) != nil && memchr(p, 0xbb, raw.count) != nil)
        || memchr(p, 0x5c, raw.count) != nil
    else { return nil }
    var i = 0
    while i + 18 <= raw.count {
      let a = (p + i).loadUnaligned(as: SIMD16<UInt8>.self)
      let b = (p + i + 1).loadUnaligned(as: SIMD16<UInt8>.self)
      let c = (p + i + 2).loadUnaligned(as: SIMD16<UInt8>.self)
      let mark = (a ^ 0xef) | (b ^ 0xbb) | (c ^ 0xbf)
      let escape = (a ^ 0x5c) | (b ^ 0x75) | ((c | 0x20) ^ 0x66)
      if mark.min() == 0 || escape.min() == 0 { break }
      i += 16
    }
    while i + 2 < raw.count {
      if raw[i] == 0xef && raw[i + 1] == 0xbb && raw[i + 2] == 0xbf { return i }
      if raw[i] == 0x5c && raw[i + 1] == 0x75 && raw[i + 2] | 0x20 == 0x66 { return i }
      i += 1
    }
    return nil
  }

  private static func protect(_ line: Data) -> (data: Data, markers: Markers)? {
    line.withUnsafeBytes { raw -> (Data, Markers)? in
      guard let first = candidate(raw) else { return nil }
      let b = raw.bindMemory(to: UInt8.self)
      guard let bytes = b.baseAddress else { return nil }
      // In compact JSON a field can start directly after colon + quote.
      // This quote cannot be escaped. Other positions need full escape tracking.
      var inside = first >= 2 && b[first - 2] == UInt8(ascii: ":") && b[first - 1] == UInt8(ascii: "\"")
      var start = 0, i = inside ? first : 0, count = 0
      var result = Data()
      while i < b.count {
        if b[i] == UInt8(ascii: "\"") { inside.toggle() }
        if inside && b[i] == UInt8(ascii: "\\") {
          // Skip escaped backslashes and quotes. Only an actual Unicode escape can match.
          guard i + 5 < b.count, b[i + 1] == UInt8(ascii: "u"),
            b[i + 2] | 0x20 == UInt8(ascii: "f"), b[i + 3] | 0x20 == UInt8(ascii: "e"),
            b[i + 4] | 0x20 == UInt8(ascii: "f"), b[i + 5] | 0x20 == UInt8(ascii: "f")
          else { i += 2; continue }
        } else if !inside || b[i] != 0xef || i + 2 >= b.count
          || b[i + 1] != 0xbb || b[i + 2] != 0xbf {
          i += 1
          continue
        }
        if start == 0 {
          // Leave UTF-16/32 detection, invalid NULs and the packet BOM to Foundation.
          guard memchr(bytes, 0, raw.count) == nil else { return nil }
          result.reserveCapacity(raw.count + 16)
        }
        result.append(bytes + start, count: i - start)
        result.append(contentsOf: [0x20, 0xef, 0xbb, 0xbf])
        i += b[i] == UInt8(ascii: "\\") ? 6 : 3
        start = i
        count += 1
        // Skip a long unmarked tail once. Never rescan it for each marker.
        if count == 1 && candidate(UnsafeRawBufferPointer(rebasing: raw[i...])) == nil { break }
      }
      guard count > 0 else { return nil }
      result.append(bytes + start, count: b.count - start)
      return (result, count > 1 ? .multiple : (start > b.count / 2 ? .secondHalf : .firstHalf))
    }
  }

  private static func restoredText(_ text: String) -> String? {
    guard text.utf8.count >= 4 else { return nil }
    var source = text
    return source.withUTF8 { b -> String? in
      guard let base = b.baseAddress else { return nil }
      var start = 0, i = 0, bytes = [UInt8]()
      while i + 2 < b.count, let hit = memchr(base + i, 0xef, b.count - i - 2) {
        let next = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(hit))
        i = next + 1
        guard next > start, b[next - 1] == 0x20,
          b[next + 1] == 0xbb, b[next + 2] == 0xbf else { continue }
        if start == 0 { bytes.reserveCapacity(b.count) }
        bytes.append(contentsOf: b[start..<(next - 1)])
        start = next
      }
      guard start != 0 else { return nil }
      bytes.append(contentsOf: b[start...])
      return String(decoding: bytes, as: UTF8.self)
    }
  }

  // nil means this subtree is unchanged. A single marker can be in
  // either the key or its value, never in both.
  private static func restore(_ value: Any, markers: Markers) -> Any? {
    if let text = value as? String { return restoredText(text) }
    if var rows = value as? [Any] {
      var changed = false
      // Byte position only chooses search order. Variable-size rows
      // require a real match before we stop or replace anything.
      for offset in rows.indices {
        let i = markers == .secondHalf ? rows.count - 1 - offset : offset
        if let field = restore(rows[i], markers: markers) {
          rows[i] = field
          changed = true
          if markers != .multiple { break }
        }
      }
      return changed ? rows : nil
    }
    guard let object = value as? [String: Any] else { return nil }
    if markers != .multiple {
      for (key, field) in object {
        if let original = restoredText(key) {
          var copy = object
          copy.removeValue(forKey: key)
          copy[original] = field
          return copy
        }
        if let original = restore(field, markers: markers) {
          var copy = object
          copy[key] = original
          return copy
        }
      }
      return nil
    }
    // Multiple original keys may be spaced variants of one another.
    // Build a new dictionary so a restored key cannot clobber a pending key.
    var output = [String: Any](minimumCapacity: object.count)
    for (key, field) in object {
      output[restoredText(key) ?? key] = restore(field, markers: markers) ?? field
    }
    return output
  }
}
