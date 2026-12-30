import func CoreFoundation.CFGetTypeID
import func CoreFoundation.CFBooleanGetTypeID
import Foundation
#if canImport(Darwin)
  import Darwin
  import CFNetwork
#else
  import Glibc
#endif

enum TandemClient {
  static let info = ["name": "tandem",
    "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"]
}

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

// Finder doesn't source the user's shell profile. Use the same absolute
// locations for the sidebar, chat, quota and one-shot sessions. Never
// consult the project directory or run a shell to discover a command.
struct AgentExecutable: Sendable {
  let url: URL
  let path: String
  enum Missing: LocalizedError {
    case command(Engine), node
    var errorDescription: String? {
      switch self {
      case .command(let engine): "未找到 \(engine.command)，请先安装官方 CLI。"
      case .node: "已找到 codex，但缺少启动它所需的 Node.js。请安装 Node.js 或在 ~/.local/bin 中链接 node 后重试。"
      }
    }
    var retry: String {
      switch self {
      case .command(let engine): "未找到 \(engine.command)，安装后重试"
      case .node: "缺少 Node.js，安装后重试"
      }
    }
  }
  static func locate(_ engine: Engine) async throws -> Self {
    try Task.checkCancellation()
    let tool = try await Task.detached(priority: .userInitiated) { try find(engine) }.value
    try Task.checkCancellation()
    return tool
  }

  func serverEnvironment(_ inherited: [String: String], engine: Engine, proxies: Bool = true) -> [String: String] {
    var env = inherited.filter {
      ["HOME", "USER", "LANG", "TMPDIR", "LOGNAME", "SHELL", "CODEX_HOME", "XDG_CONFIG_HOME"]
        .contains($0.key)
    }
    env["PATH"] = path
    // Only the official daemon should host Remote. Never change global pairing or the parent environment.
    if engine == .codex { env["CODEX_INTERNAL_APP_SERVER_REMOTE_CONTROL_DISABLED"] = "1" }
    guard proxies else { return env }
    // Finder-launched apps may not inherit a shell's proxy variables.
    #if canImport(CFNetwork)
      let system = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? Object ?? [:]
    #else
      let system = Object()
    #endif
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
    return env
  }

  private static func needsNode(_ url: URL) -> Bool {
    let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var bytes = [UInt8](repeating: 0, count: 80)
    let size = read(fd, &bytes, bytes.count)
    guard size > 0, bytes[0] == UInt8(ascii: "#") else { return false }
    let line = bytes.prefix(size).prefix { $0 != 10 && $0 != 13 }
    return String(decoding: line, as: UTF8.self).split(whereSeparator: \.isWhitespace)
      == ["#!/usr/bin/env", "node"]
  }

  static func find(_ engine: Engine, home: String = NSHomeDirectory(),
    system: [String] = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
  ) throws -> Self {
    func installed(_ name: String, in directory: String) -> Bool {
      let file = directory + "/" + name
      var info = stat()
      return fstatat(AT_FDCWD, file, &info, 0) == 0 && info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
        && access(file, X_OK) == 0
    }
    func valid(_ directory: String) -> Bool {
      directory.utf8.first == UInt8(ascii: "/") && !directory.utf8.contains(UInt8(ascii: ":"))
        && !directory.utf8.contains(0)
    }
    let standard = ([home + "/.local/bin"] + system).filter(valid)
    let packages = engine == .codex ? [
      "/.volta/bin", "/Library/pnpm/bin", "/Library/pnpm", "/.local/share/pnpm/bin",
      "/.local/share/pnpm", "/.npm-global/bin", "/.nvm/current/bin",
    ].map { home + $0 }.filter(valid) : []
    let nvm = home + "/.nvm/versions/node"
    func nodeVersions() -> [String] {
      guard valid(nvm), let names = try? FileManager.default.contentsOfDirectory(atPath: nvm) else { return [] }
      // Limit discovery to nvm's installed version directories. A local
      // .nvmrc or an alias file is never interpreted as a path.
      return names.filter { name in
        guard name.first == "v" else { return false }
        let parts = name.dropFirst().split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 3 && parts.allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }
      }.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        .map { nvm + "/" + $0 + "/bin" }
        .filter { installed("node", in: $0) }
    }

    var versions: [String]?
    var directory = (standard + packages).first { installed(engine.command, in: $0) }
    if directory == nil && engine == .codex {
      versions = nodeVersions()
      directory = versions?.first { installed(engine.command, in: $0) }
    }
    guard let directory else { throw Missing.command(engine) }
    let url = URL(fileURLWithPath: directory + "/" + engine.command, isDirectory: false)
    var directories = standard
    if !standard.contains(directory) { directories.insert(directory, at: 0) }
    if engine == .codex {
      // npm's #!/usr/bin/env node is resolved by the child. A symlink
      // in ~/.local/bin may still point to a version-specific launcher.
      let actual = url.resolvingSymlinksInPath().path
      let root = URL(fileURLWithPath: nvm, isDirectory: true).resolvingSymlinksInPath().path + "/"
      if actual.utf8.starts(with: root.utf8) {
        let bins = versions ?? nodeVersions()
        versions = bins
        if let bin = bins.first(where: {
          let parent = URL(fileURLWithPath: $0, isDirectory: true).deletingLastPathComponent()
            .resolvingSymlinksInPath().path
          return actual.utf8.starts(with: (parent + "/").utf8)
        }) {
          directories.removeAll { $0 == bin }
          directories.insert(bin, at: 0)
        }
      }
      if !directories.contains(where: { installed("node", in: $0) }) {
        if let node = packages.first(where: { installed("node", in: $0) }) ?? (versions ?? nodeVersions()).first {
          directories.append(node)
        } else if needsNode(url) {
          // A stale npm link can survive a switch to Homebrew. Skip
          // only a launcher whose required interpreter is unavailable.
          for alternate in standard where alternate != directory && installed(engine.command, in: alternate) {
            let file = URL(fileURLWithPath: alternate + "/" + engine.command, isDirectory: false)
            guard !needsNode(file) else { continue }
            let path = [alternate] + standard.filter { $0 != alternate }
            return Self(url: file, path: path.joined(separator: ":"))
          }
          throw Missing.node
        }
      }
    }
    return Self(url: url, path: directories.joined(separator: ":"))
  }
}

// One short-lived stdio connection per operation. Never answer a server request
// with approval, and never start a turn, log in, or request credential values.
struct Bridge {
  static func run(_ engine: Engine, list: Bool) throws -> Snapshot {
    let tool = try AgentExecutable.find(engine)
    let proc = Process()
    let input = Pipe()
    let output = Pipe()
    proc.executableURL = tool.url
    proc.arguments = engine == .codex ? ["app-server"] : ["acp", "--disable-telemetry"]
    proc.currentDirectoryURL = URL(fileURLWithPath: "/")
    proc.environment = tool.serverEnvironment(ProcessInfo.processInfo.environment, engine: engine, proxies: false)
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
          guard WireJSON.replyID(obj) == id else { continue }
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
    let client = TandemClient.info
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
  // Foundation also bridges JSON true to Int(1). A boolean must never
  // acknowledge a numeric call or resolve an approval with the same ID.
  static func integerID(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber,
      CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    return number as? Int
  }

  static func replyID(_ packet: [String: Any]) -> Int? {
    guard packet["method"] == nil else { return nil }
    return integerID(packet["id"])
  }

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
        return SourceText.validUTF8(UnsafeBufferPointer(rebasing: bytes[1...]))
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
    guard raw.count >= 3, let p = raw.baseAddress else { return nil }
    var i = 0
    if memchr(p, 0xef, raw.count) == nil || memchr(p, 0xbb, raw.count) == nil {
      // A newline next to a base64 attachment shouldn't put all of its
      // megabytes through the vector loop. Skip a few sparse escapes,
      // then resume the dense scan at the first unchecked byte.
      for _ in 0..<8 {
        guard i + 2 < raw.count, let hit = memchr(p + i, 0x5c, raw.count - i - 2) else { return nil }
        i = p.distance(to: UnsafeRawPointer(hit))
        if raw[i + 1] == 0x75 && raw[i + 2] | 0x20 == 0x66 { return i }
        i += 1
      }
    }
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

// The official daemon owns the threads and Remote enrollment. Each Tandem
// client owns only its Unix socket. Never spawn a second writer on failure.
actor SharedCodexHost {
  static let shared = SharedCodexHost()
  static let preference = "Tandem.sharedCodex"
  #if SHARED_SERVER_TEST
    static let enabled = true
  #else
    static let enabled = UserDefaults.standard.bool(forKey: preference)
  #endif
  static var socketPath: String {
    let home = ProcessInfo.processInfo.environment["CODEX_HOME"] ?? NSHomeDirectory() + "/.codex"
    return home + "/app-server-control/app-server-control.sock"
  }

  #if os(macOS) && !SHARED_SERVER_TEST
    static let migration = Task.detached { try? await LegacyCodexService.retireIfIdle() }
  #endif
  private var lastStart: ContinuousClock.Instant?
  func ensureRunning() throws {
    try Task.checkCancellation()
    if FileManager.default.fileExists(atPath: Self.socketPath) { return }
    #if SHARED_SERVER_TEST
      throw Issue("缺少隔离测试服务。")
    #else
      if let lastStart, lastStart.duration(to: .now) < .seconds(5) {
        throw Issue("Codex 后台服务尚未就绪，请稍后重试。")
      }
      lastStart = .now
      let tool = try AgentExecutable.find(.codex)
      let child = Process()
      child.executableURL = tool.url
      // Idempotent startup respects the user's existing Remote setting.
      // Do not enable, disable, pair, restart or stop the official daemon.
      child.arguments = ["app-server", "daemon", "start"]
      child.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
      var environment = tool.serverEnvironment(ProcessInfo.processInfo.environment, engine: .codex)
      environment.removeValue(forKey: "CODEX_INTERNAL_APP_SERVER_REMOTE_CONTROL_DISABLED")
      child.environment = environment
      child.standardInput = FileHandle.nullDevice
      child.standardOutput = FileHandle.nullDevice
      child.standardError = FileHandle.nullDevice
      try child.run()
      child.waitUntilExit()
      guard child.terminationStatus == 0 else {
        throw Issue("无法启动 Codex 官方后台服务，请检查 CLI 版本及 daemon 状态。")
      }
    #endif
  }
}

#if os(macOS) && !SHARED_SERVER_TEST
// One-time upgrade from the private 0.16 loopback service. A live writer
// cannot move between servers. Leave it alone until all tasks and clients
// are gone. Never boot out the official daemon or change the user's pairing.
enum LegacyCodexService {
  private static let target = "gui/\(getuid())/local.tandem.codex-shared"
  private static let endpoint = "127.0.0.1:47831"
  private static let token = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Tandem/SharedCodex/token")

  private static func output(_ executable: String, _ args: [String]) throws -> String {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = args
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw Issue("旧版服务状态未确认。") }
    return String(decoding: data, as: UTF8.self)
  }

  private static func owner(clients: Int) throws -> String? {
    let job = try output("/bin/launchctl", ["print", target])
    let lines = job.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
    guard lines.contains(token.path), lines.contains("ws://" + endpoint), lines.contains("app-server"),
      let line = lines.first(where: { $0.hasPrefix("pid = ") }),
      let pid = Int(line.dropFirst(6)), pid > 1 else { return nil }
    let sockets = try output("/usr/sbin/lsof", ["-nP", "-a", "-p", String(pid), "-iTCP:47831", "-Fn"])
      .components(separatedBy: "\n").filter { $0.hasPrefix("n") }
    guard sockets.contains("n" + endpoint), sockets.count == clients + 1 else { return nil }
    return String(pid)
  }

  private final class LocalOnly: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
      completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
  }

  static func retireIfIdle() async throws {
    guard FileManager.default.fileExists(atPath: token.path), let pid = try owner(clients: 0) else { return }
    let key = try String(contentsOf: token, encoding: .utf8)
    guard key.count == 64, key.allSatisfy({ $0.isHexDigit }) else { return }
    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = [:]
    config.urlCredentialStorage = nil
    config.timeoutIntervalForRequest = 3
    let session = URLSession(configuration: config, delegate: LocalOnly(), delegateQueue: nil)
    var request = URLRequest(url: URL(string: "ws://" + endpoint)!)
    request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
    let socket = session.webSocketTask(with: request)
    socket.resume()
    defer { socket.cancel(with: .goingAway, reason: nil); session.invalidateAndCancel() }
    let timeout = Task {
      try await Task.sleep(for: .seconds(5))
      socket.cancel(with: .goingAway, reason: nil)
    }
    defer { timeout.cancel() }

    func call(_ id: Int, _ method: String, _ params: Object) async throws -> Object {
      let data = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params])
      try await socket.send(.string(String(decoding: data, as: UTF8.self)))
      while case .string(let text) = try await socket.receive() {
        guard let reply = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object,
          reply["id"] as? Int == id, reply["method"] == nil else { continue }
        if let result = reply["result"] as? Object { return result }
        break
      }
      throw Issue("无法确认旧服务是否空闲。")
    }
    _ = try await call(1, "initialize", ["clientInfo": TandemClient.info])
    try await socket.send(.string(#"{"method":"initialized"}"#))
    let loaded = try await call(2, "thread/loaded/list", [:])
    guard let ids = loaded["data"] as? [String], loaded["nextCursor"] is NSNull else { return }
    for (index, id) in ids.enumerated() {
      let result = try await call(index + 3, "thread/read", ["threadId": id, "includeTurns": false])
      guard let thread = result["thread"] as? Object, thread["id"] as? String == id,
        let status = thread["status"] as? Object, status["type"] as? String == "idle" else { return }
    }
    guard try owner(clients: 1) == pid, socket.state == .running else { return }
    _ = try output("/bin/launchctl", ["bootout", target])
    for _ in 0..<40 {
      if kill(pid_t(pid)!, 0) < 0 && errno == ESRCH {
        if (try? String(contentsOf: token, encoding: .utf8)) == key {
          try? FileManager.default.removeItem(at: token)
        }
        return
      }
      try await Task.sleep(for: .milliseconds(50))
    }
  }
}
#endif
