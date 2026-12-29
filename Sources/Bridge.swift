import func CoreFoundation.CFGetTypeID
import func CoreFoundation.CFBooleanGetTypeID
import Foundation
#if canImport(Darwin)
  import Darwin
  import CFNetwork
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
    // Only Desktop should host Remote. Never change global pairing or the parent environment.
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

// A launchd job belongs to the login session, never to an individual tab.
// Capture the preference once so a settings change cannot split live writers.
actor SharedCodexHost {
  static let shared = SharedCodexHost()
  static let preference = "Tandem.sharedCodex"
  #if SHARED_SERVER_TEST
    static let enabled = true
  #else
    static let enabled = UserDefaults.standard.bool(forKey: preference)
  #endif
  static let label = "local.tandem.codex-shared"
  static let directory = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Tandem/SharedCodex", isDirectory: true)
  static let tokenFile = directory.appendingPathComponent("token")
  private static let job = directory.appendingPathComponent("host.plist")
  private static let domain = "gui/\(getuid())"
  private static let target = domain + "/" + label
  private var endpoint: Endpoint?
  private var stopped = false

  struct Endpoint: Sendable {
    let port: Int
    let token: String
    var url: URL { URL(string: "ws://127.0.0.1:\(port)")! }
  }

  // Keep the bearer credential out of process arguments and the launch plist.
  static func specification(_ tool: AgentExecutable, _ address: URL, environment: [String: String]) -> [String: Any] {
    let env = tool.serverEnvironment(environment, engine: .codex)
    return [
      "Label": label, "RunAtLoad": true, "KeepAlive": true, "ThrottleInterval": 5,
      "WorkingDirectory": NSHomeDirectory(),
      "ProgramArguments": [tool.url.path, "app-server", "--listen", address.absoluteString,
        "--ws-auth", "capability-token", "--ws-token-file", tokenFile.path],
      "EnvironmentVariables": env,
    ]
  }

  private func launchctl(_ command: String, _ arguments: String...) throws -> Bool {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    process.arguments = [command] + arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus == 0
  }

  func isRegistered() -> Bool {
    (try? launchctl("print", Self.target)) == true
  }

  func stop() async throws {
    if try launchctl("print", Self.target), try !launchctl("bootout", Self.target) {
      throw Issue("未能停止共享服务，请稍后重试。")
    }
    endpoint = nil
    stopped = true
    // bootout may return while the old job is still visible to launchd.
    // Keep its credential until the service is actually gone.
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while try launchctl("print", Self.target) {
      guard ContinuousClock.now < deadline else {
        throw Issue("共享服务仍在退出，请稍后确认状态。")
      }
      try await Task.sleep(for: .milliseconds(80))
    }
    for url in [Self.job, Self.tokenFile] { try? FileManager.default.removeItem(at: url) }
  }

  #if canImport(Darwin)
    // Don't bootstrap a KeepAlive job (or present its credential) over another listener.
    static func checkPort(_ port: Int) throws {
      let fd = socket(AF_INET, SOCK_STREAM, 0)
      guard fd >= 0 else { throw Issue("无法检查本机共享端口。") }
      defer { Darwin.close(fd) }
      var local = sockaddr_in()
      local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
      local.sin_family = sa_family_t(AF_INET)
      local.sin_port = UInt16(port).bigEndian
      local.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
      let status = withUnsafePointer(to: &local) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
      guard status == 0 else { throw Issue("无法使用本机端口 \(port)，请检查端口占用。") }
    }
  #endif

  func address() throws -> Endpoint {
    guard !stopped else { throw Issue("共享服务已停止，请重新启动 Tandem。") }
    if let endpoint {
      guard try launchctl("print", Self.target) else {
        throw Issue("共享服务已退出，请重新启动 Tandem。")
      }
      return endpoint
    }
    #if SHARED_SERVER_TEST
      guard let home = ProcessInfo.processInfo.environment["CODEX_HOME"],
        let testPort = Int(ProcessInfo.processInfo.environment["TANDEM_TEST_PORT"] ?? ""),
        (1024...65535).contains(testPort) else { throw Issue("缺少测试端口。") }
      let test = Endpoint(port: testPort, token: try String(contentsOfFile: home + "/test-token", encoding: .utf8))
      return test
    #else
      let fm = FileManager.default
      let port = 47831
      let running = try launchctl("print", Self.target)
      try fm.createDirectory(at: Self.directory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      let attrs = try fm.attributesOfItem(atPath: Self.directory.path)
      guard attrs[.type] as? FileAttributeType == .typeDirectory,
        attrs[.ownerAccountID] as? UInt32 == getuid(), let bits = attrs[.posixPermissions] as? Int,
        bits & 0o077 == 0 else { throw Issue("共享服务目录必须仅当前用户可访问。") }
      let token: String
      if running {
        token = try String(contentsOf: Self.tokenFile, encoding: .utf8)
        guard token.count == 64, token.allSatisfy({ $0.isHexDigit }) else {
          throw Issue("共享服务凭据无效，请在设置中停止服务后重新启动。")
        }
      } else {
        #if canImport(Darwin)
          try Self.checkPort(port)
        #endif
        token = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        try Data(token.utf8).write(to: Self.tokenFile, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.tokenFile.path)
      }
      let address = Endpoint(port: port, token: token)
      if !running {
        let tool = try AgentExecutable.find(.codex)
        let plist = Self.specification(tool, address.url, environment: ProcessInfo.processInfo.environment)
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
          .write(to: Self.job, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.job.path)
        // launchd retains the job. Don't leave proxy settings in a file.
        defer { try? fm.removeItem(at: Self.job) }
        guard try launchctl("bootstrap", Self.domain, Self.job.path) else {
          throw Issue("无法在当前登录会话启动共享服务。请检查 launchd 和 Codex CLI。")
        }
      }
      endpoint = address
      return address
    #endif
  }
}
