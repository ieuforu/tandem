#if HISTORY_OFFLINE
import Foundation
#else
import SwiftUI
import UniformTypeIdentifiers
import WebKit
#endif

#if LIVE
  @testable import TandemCore
#endif

enum ReplyState: Equatable {
  case idle, working, approval, question, stopping, done, stopped, failed, unknown
  @MainActor static func current(_ chat: Chat, fallback: Self = .idle) -> Self {
    if chat.running {
      if chat.stopping { return .stopping }
      #if !LEGACY_QUESTIONS
        if chat.requests.first?.form != nil { return .question }
      #endif
      return chat.requests.isEmpty ? .working : .approval
    }
    #if !LEGACY_RUNTIME
      if chat.lastStatus == "unknown" { return .unknown }
    #endif
    guard chat.ready, !chat.lines.isEmpty else { return .idle }
    #if LEGACY_CORE
      return fallback
    #else
      return chat.lastStatus.isEmpty ? .idle : ReplyState.result(chat.lastStatus)
    #endif
  }
  static func result(_ status: String) -> Self {
    switch status {
    case "completed": return .done
    case "interrupted", "cancelled": return .stopped
    case "failed": return .failed
    default: return .unknown
    }
  }

  // A question does not settle parallel tools. An approval can gate a
  // command itself, but never a concurrent wait for another agent.
  func tracks(_ kind: ToolActivity.Kind) -> Bool {
    #if !LEGACY_COLLABORATION
      if self == .approval && kind == .collaboration { return true }
    #endif
    return self == .working || self == .question
  }

  func showsBadge(liveTool: Bool) -> Bool {
    self != .idle && self != .done && !(self == .working && liveTool)
  }
}

extension Line {
  // Only an entire agent message can be a completion marker. Never interpret
  // a quoted example, a code block, user input or tool output as UI metadata.
  struct BrowserCompletion {
    // Compile on the first candidate in this projection. Regex is not
    // Sendable, so keep it local to the pass instead of sharing a cache.
    private lazy var pattern = /::browser-complete\{title="([^"\r\n]+)"\}\s*/
    mutating func title(of line: Line) -> String? {
      guard line.kind == .agent, line.text.hasPrefix("::browser-complete{"),
        let match = line.text.wholeMatch(of: pattern)
      else { return nil }
      return String(match.1)
    }
  }
  var browserCompletionTitle: String? {
    var completion = BrowserCompletion()
    return completion.title(of: self)
  }

  var activityKind: ToolActivity.Kind { activity?.kind ?? .other }
  var activityTurn: Substring? {
    #if LEGACY_PROMPT
      guard let slash = id.firstIndex(of: "/") else { return nil }
      return id[..<slash]
    #else
      // Use the history parser's ASCII fast path and grapheme fallback.
      // An unscoped ID remains nil, unlike a standalone history key.
      let key = turnKey
      return key.endIndex == id.endIndex ? nil : key
    #endif
  }
  var activityIcon: String {
    switch activityKind {
    case .image: return "photo.on.rectangle"
    case .web: return "globe"
    case .edit: return "square.and.pencil"
    case .plan: return "checklist"
    case .shell:
      switch activity?.actions.first {
      case .read: return "doc.text"
      case .search: return "magnifyingglass"
      case .list: return "folder"
      default: return "terminal"
      }
    #if !LEGACY_COLLABORATION
    case .collaboration: return "person.2"
    #endif
    #if !LEGACY_REVIEW
    case .review: return "doc.text.magnifyingglass"
    #endif
    case .other: return "wrench.and.screwdriver"
    }
  }
  // Display just a familiar executable, never arguments, environment
  // variables or a guessed description of an opaque script.
  private var commandTitle: String {
    var prefix = text.prefix(192)[...]
    for wrapper in ["/bin/zsh -lc ", "/bin/bash -lc ", "/bin/sh -c "]
    where prefix.hasPrefix(wrapper) {
      prefix = prefix.dropFirst(wrapper.count)
      if prefix.first == "\"" || prefix.first == "'" { prefix = prefix.dropFirst() }
      break
    }
    let head = prefix.prefix { !$0.isWhitespace && $0 != "'" && $0 != "\"" }
    let name = (String(head) as NSString).lastPathComponent
    switch name {
    case "swiftc", "swift", "xcodebuild", "xcrun", "git", "rg", "node", "npm", "pnpm", "bun",
      "python3", "go", "cargo", "make", "cmake", "pytest", "sips", "bash", "zsh":
      return "运行 " + name
    default: return "执行命令"
    }
  }
  var activityTitle: String {
    guard let a = activity else { return label.isEmpty ? "工具调用" : label }
    func name(_ path: String) -> String {
      path.isEmpty ? "" : " " + (path as NSString).lastPathComponent
    }
    switch a.kind {
    case .shell:
      switch a.actions.first {
      case .read(let path): return "读取" + (path.isEmpty ? "文件" : name(path))
      case .list(let path): return "列出目录" + name(path)
      case .search(let query):
        return query.isEmpty ? "搜索文件" : "搜索 “" + String(query.prefix(64)) + "”"
      default: return commandTitle
      }
    case .web:
      #if !LEGACY_WEB_SEARCH
        if let action = a.webAction {
          let first = a.title.prefix(60).prefix { !$0.isNewline }
          let detail = first.isEmpty ? "" : " “" + first + "”"
          switch action {
          case .search(let count): return "搜索网页" + detail + (count > 1 ? " · \(count) 条查询" : "")
          case .openPage: return first.isEmpty ? action.label : action.label + " " + first
          case .findInPage, .other: return action.label + detail
          }
        }
      #endif
      return a.title.isEmpty ? "搜索网页" : "搜索网页 “" + String(a.title.prefix(60)) + "”"
    case .plan: return "更新计划"
    case .image: return "查看图片" + name(a.paths.first ?? "")
    case .edit:
      if a.paths.count == 1 { return "修改" + name(a.paths[0]) }
      return a.paths.isEmpty ? "修改文件" : "修改 \(a.paths.count) 个文件"
    #if !LEGACY_COLLABORATION
    case .collaboration: return a.title
    #endif
    #if !LEGACY_REVIEW
    case .review: return a.title
    #endif
    case .other:
      #if !LEGACY_EXTERNAL_TOOLS
        if let tool = a.external {
          let title = a.title.isEmpty ? label : a.title
          if tool == .mcp, a.state == .active, !text.isEmpty {
            let message = text.prefix(80).prefix { !$0.isNewline }
            if !message.isEmpty { return title + " · " + message }
          }
          return title
        }
      #endif
      return a.title.isEmpty ? "调用工具" : a.title
    }
  }
}

#if !LEGACY_COLLABORATION && !LEGACY_CORE && !LEGACY_RUNTIME
// Only snapshots from this turn belong in the inspector. Rebuild on replay
// so a corrected item, a removed child or a restarted task can change counts.
struct AgentTree: Equatable {
  enum Status: String {
    case running = "运行中", completed = "已完成", waiting = "等待中", starting = "启动中"
    case failed = "失败", interrupted = "已中断", closed = "已关闭", missing = "未找到", unknown = "未知"

    init?(_ value: Substring) {
      switch value {
      case "已启动", "running", "started", "resumed": self = .running
      case "waiting", "pending": self = .waiting
      case "pendingInit": self = .starting
      case "completed": self = .completed
      case "failed", "errored": self = .failed
      case "interrupted", "canceled", "cancelled": self = .interrupted
      case "shutdown": self = .closed
      case "notFound": self = .missing
      case "unknown", "状态未知": self = .unknown
      default: self.init(rawValue: String(value))
      }
    }
  }

  struct Node: Identifiable, Equatable {
    let id: String
    var path = ""
    var status: Status = .unknown
    var durationMs: Int?
    var depth = 0
    var name: String { path.split(separator: "/").last.map(String.init) ?? id }
  }

  let turn: String
  let nodes: [Node]
  var completed: Int { nodes.lazy.filter { $0.status == .completed }.count }
  var failures: Int { nodes.lazy.filter { $0.status == .failed || $0.status == .missing }.count }

  @MainActor static func current(_ chat: Chat, records: [Line]) -> Self? {
    guard chat.codex, !chat.ended, !chat.sessionID.isEmpty,
      chat.running || chat.lastStatus != "unknown" else { return nil }
    #if !LEGACY_SESSION_WRITER
      guard !chat.requiresAccountConfirmation else { return nil }
    #endif
    // While a new turn is starting there may be no ID yet. The previous
    // turn is not a fallback for that interval.
    return Self(records: records, turn: chat.running ? chat.activeTurn : chat.lastTurnID, parent: chat.sessionID)
  }

  init?(records: [Line], turn: String, parent: String) {
    guard !turn.isEmpty else { return nil }
    self.turn = turn
    var agents = [String: Node](), order = [String]()
    func observe(_ id: String, _ status: Status?, path: String = "", durationMs: Int? = nil, restarted: Bool = false) {
      guard !id.isEmpty, id != parent, !id.contains(where: \.isWhitespace) else { return }
      if agents[id] == nil { order.append(id) }
      var node = agents[id] ?? Node(id: id)
      if path.hasPrefix("/"), path != "/root", !path.hasSuffix("/"), !path.contains("//"),
        !path.contains(where: \.isNewline), !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
      {
        node.path = path
      }
      if restarted {
        node.status = .unknown
        node.durationMs = nil
      }
      if let status {
        if node.status != status { node.durationMs = nil }
        node.status = status
      }
      if let durationMs { node.durationMs = durationMs }
      agents[id] = node
    }
    for row in records where row.kind == .tool && row.activity?.kind == .collaboration {
      guard let key = row.activityTurn, key.utf8.elementsEqual(turn.utf8),
        let activity = row.activity else { continue }
      #if LEGACY_ACTIVITY_METADATA
        guard row.label == "子代理" else { continue }
        if activity.title.hasPrefix("子代理 ") {
          if let event = Self.lifecycle(row, title: activity.title) {
            observe(event.id, event.status, path: event.path)
          }
        } else {
          for (id, status) in Self.targets(row, activity: activity, known: agents) { observe(id, status) }
        }
      #else
        for event in activity.agentSnapshots {
          let status: Status? = event.status.isEmpty || event.status == "interacted"
            ? nil : Status(event.status[...]) ?? .unknown
          observe(event.id, status, path: event.path, durationMs: event.durationMs, restarted: event.restarted)
        }
      #endif
    }
    guard order.count > 1 else { return nil }

    // An edge needs a unique full parent path. A shared leaf name, call
    // order or an omitted intermediate agent cannot establish parentage.
    let paths = Dictionary(grouping: agents.values.filter { !$0.path.isEmpty }, by: \.path)
    var children = [String: [Node]]()
    for id in order {
      guard let node = agents[id] else { continue }
      let parentPath = node.path.prefix(upTo: node.path.lastIndex(of: "/") ?? node.path.endIndex)
      let matches = paths[String(parentPath)]
      let owner = matches?.count == 1 && matches?.first?.path.utf8.elementsEqual(parentPath.utf8) == true
        ? matches?.first?.id : nil
      children[owner ?? "", default: []].append(node)
    }
    var rows = [Node]()
    func append(_ id: String, depth: Int) {
      for var child in children[id] ?? [] {
        child.depth = depth
        rows.append(child)
        append(child.id, depth: depth + 1)
      }
    }
    append("", depth: 0)
    nodes = rows
  }
}

#if LEGACY_ACTIVITY_METADATA
private extension AgentTree {
  static func thread(_ token: Substring) -> Bool {
    !token.isEmpty && token.utf8.count <= 128 && token.allSatisfy {
      $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")
    }
  }

  // Live hosts expose ToolActivity.collaboration's display fields, not the
  // original JSON. Lifecycle notices have a fixed title/path/thread prefix.
  // The optional model and the duration of a parent RPC are not child data.
  static func lifecycle(_ row: Line, title: String) -> (id: String, path: String, status: Status?)? {
    guard row.activity?.state == .unspecified, row.text.utf8.count <= 4096 else { return nil }
    let fields = row.text.split(separator: "\n", omittingEmptySubsequences: false)
    guard (2...4).contains(fields.count), fields[0].utf8.elementsEqual(title.utf8) else { return nil }
    let path = fields[1].hasPrefix("/root/") ? String(fields[1]) : ""
    let index = path.isEmpty ? 1 : 2
    guard fields.indices.contains(index), thread(fields[index]), fields.count <= index + 2 else { return nil }
    let id = String(fields[index])
    let leaf = path.split(separator: "/").last.map(String.init) ?? id
    let prefix = "子代理 " + leaf.prefix(48) + " "
    guard title.hasPrefix(prefix), !path.hasSuffix("/"), !path.contains("//") else { return nil }
    let event = title.dropFirst(prefix.count)
    return (id, path, event == "有新互动" ? nil : Status(event) ?? .unknown)
  }

  static func targets(_ row: Line, activity: ToolActivity, known: [String: Node]) -> [(String, Status?)] {
    guard activity.state == .active || activity.state == .done, row.text.utf8.count <= 256 << 10 else { return [] }
    let fields = row.text.split(separator: "\n", omittingEmptySubsequences: false)
    guard fields.count >= 2, let tool = fields[0].split(separator: " ").first,
      fields[0] == tool || fields[0].hasPrefix(tool + " · ") else { return [] }
    let body = fields.dropFirst()
    func snapshot(_ field: Substring) -> (String, Status)? {
      guard field.utf8.count <= 192, let separator = field.range(of: " · "),
        thread(field[..<separator.lowerBound]), let status = Status(field[separator.upperBound...]) else { return nil }
      return (String(field[..<separator.lowerBound]), status)
    }
    switch tool {
    case "wait", "wait_agent", "waitAgent", "listAgents", "list_agents":
      // A wait's own completion says nothing about its recipients. Accept
      // interleaved messages only with an exact count of distinct state
      // records. Lists without a count must be a pure block of states.
      let title = activity.title.split(separator: " ")
      let count: Int?
      if tool == "wait" {
        count = title.first == "等待" ? title.dropFirst().first.flatMap { Int($0) } : 1
      } else {
        count = activity.state == .active && tool.hasPrefix("wait") ? body.count : nil
      }
      if count == body.count {
        // A receiver without a state establishes identity only, including
        // partial results where some peers have yet to report.
        var targets = [(String, Status?)]()
        for field in body {
          if let (id, status) = snapshot(field) { targets.append((id, status)) }
          else if thread(field) { targets.append((String(field), nil)) }
          else { return [] }
        }
        return targets
      }
      let states = body.compactMap(snapshot)
      func corroborated(_ id: String) -> Bool { known[id] != nil || UUID(uuidString: id) != nil }
      guard snapshot(fields[1]) != nil, states.count == (count ?? body.count),
        !body.contains(where: { thread($0) && corroborated(String($0)) }),
        states.allSatisfy({ corroborated($0.0) }) || (count != nil && !body.contains(where: thread)),
        Set(states.map(\.0)).count == states.count else { return [] }
      return states.map { ($0.0, $0.1) }
    case "spawnAgent", "spawn_agent", "followupTask", "followup_task", "resumeAgent", "resume_agent",
      "interruptAgent", "interrupt_agent", "closeAgent", "close_agent":
      // Never infer a transition from a sendMessage / sendInput prompt.
      // A task can also contain arbitrary text. Require a known recipient
      // or a canonical spawn ID, and reject multiple possible results.
      guard activity.state == .done, let last = body.last,
        !body.dropLast().contains(where: { snapshot($0) != nil }) else { return [] }
      let spawn = tool == "spawnAgent" || tool == "spawn_agent"
      if spawn, thread(last), UUID(uuidString: String(last)) != nil {
        return [(String(last), nil)]
      }
      if let (id, status) = snapshot(last), known[id] != nil || (spawn && UUID(uuidString: id) != nil) {
        return [(id, status)]
      }
      if ["resumeAgent", "resume_agent", "followupTask", "followup_task"].contains(tool),
        thread(last), known[String(last)] != nil { return [(String(last), .unknown)] }
      return []
    default: return []
    }
  }
}
#endif
#endif

// Keep only the latest pending batch. Continuous stdout must not cancel
// a search before it can show its first hit.
struct ActivityFilter {
  struct Request: Equatable, Sendable {
    let query: String
    let records: [Line]

    private static func sameRow(_ a: Line, _ b: Line) -> Bool {
      SourceText.identical(a.id, b.id) && a.label == b.label && a.activity == b.activity
    }
    private static func unchanged(_ a: Line, _ b: Line) -> Bool {
      SourceText.identical(a.text, b.text) && sameRow(a, b)
    }
    static func == (a: Self, b: Self) -> Bool {
      a.query == b.query && (a.query.isEmpty || (a.records.count == b.records.count
        && a.records.reversed().elementsEqual(b.records.reversed(), by: unchanged)))
    }

    // A metadata hit remains valid across replacement progress messages.
    // Derived titles (such as the executable in a command) can depend on
    // the text, so only cache hits guaranteed by sameRow.
    private func matchesMetadata(_ row: Line) -> Bool {
      if row.label.localizedCaseInsensitiveContains(query) { return true }
      #if !LEGACY_EXTERNAL_TOOLS
        if let activity = row.activity, activity.external != nil {
          return activity.title.localizedCaseInsensitiveContains(query)
        }
      #endif
      return false
    }

    func scan(after previous: Matches?) throws -> Matches {
      var hits = [String: Matches.Hit]()
      let old = previous?.request.query == query ? previous : nil
      for (i, row) in records.enumerated() {
        try Task.checkCancellation()
        if let old, i < old.request.records.count, Self.unchanged(row, old.request.records[i]) {
          if let hit = old.hits[row.id], hit.index == i { hits[row.id] = hit }
        } else if matchesMetadata(row) {
          hits[row.id] = .init(index: i, metadata: true)
        } else if row.activityTitle.localizedCaseInsensitiveContains(query)
          || row.text.localizedCaseInsensitiveContains(query) {
          hits[row.id] = .init(index: i, metadata: false)
        }
      }
      return Matches(request: self, hits: hits)
    }

    func visible(_ matches: Matches?) -> [Line] {
      guard !query.isEmpty else { return Array(records.reversed()) }
      guard let matches, matches.request.query == query, !matches.hits.isEmpty else { return [] }
      // Use current rows for display and copy, including newer stdout.
      // Never show a replaced item while its new result is in flight.
      return records.reversed().filter { row in
        guard let hit = matches.hits[row.id] else { return false }
        let old = matches.request.records[hit.index]
        return Self.sameRow(row, old) && (hit.metadata || SourceText.starts(row.text, with: old.text))
      }
    }
  }
  struct Matches: Sendable {
    struct Hit: Sendable {
      let index: Int
      let metadata: Bool
    }
    let request: Request
    let hits: [String: Hit]
  }
  private(set) var pending: Request?
  private(set) var matches: Matches?
  private(set) var generation = 0

  mutating func submit(_ request: Request) {
    if pending?.query != request.query { generation &+= 1 }
    if matches?.request.query != request.query { matches = nil }
    pending = request.query.isEmpty ? nil : request
  }

  mutating func receive(_ result: Matches, generation: Int) {
    guard self.generation == generation else { return }
    matches = result
    if pending == result.request { pending = nil }
  }
}

// Only completed actions contribute to success totals. A compound shell
// command can report several reads, searches and an opaque remainder.
struct ActivityDigest {
  let title: String
  let icon: String
  let failureLabel: String?
  var live: String?
  var failures = 0
  var declined = 0
  var unresolved = 0
  var images: [ViewedImageSource] = []
  var additions = 0
  var deletions = 0
  init(_ records: [Line], running: Bool) {
    let kind = records.first?.activityKind ?? .other
    var paths = Set<String>()
    var edited = Set<String>()
    var unnamedReads = 0
    var searches = 0
    #if !LEGACY_WEB_SEARCH
      var webSearches = 0, queries = 0, opened = 0, finds = 0
    #endif
    var lists = 0
    var commands = 0
    var done = 0
    var unknown = 0
    var active = [Line]()
    for record in records {
      guard let item = record.activity else {
        unknown += 1
        continue
      }
      switch item.state {
      case .failed: failures += 1
      case .declined: declined += 1
      case .active: if running { active.append(record) } else { unresolved += 1 }
      case .unspecified: unknown += 1
      case .done:
        done += 1
        if item.kind == .image {
          images.append(
            contentsOf: item.paths.map { ViewedImageSource(itemID: record.id, path: $0) })
        }
        if item.kind == .edit {
          edited.formUnion(item.paths)
          additions += item.additions
          deletions += item.deletions
        }
        #if !LEGACY_WEB_SEARCH
          switch item.webAction {
          case .search(let count):
            webSearches += 1
            queries += count
          case .openPage: opened += 1
          case .findInPage: finds += 1
          case .other, nil: break
          }
        #endif
        for action in item.actions {
          switch action {
          case .read(let path): if path.isEmpty { unnamedReads += 1 } else { paths.insert(path) }
          case .search: searches += 1
          case .list: lists += 1
          case .command: commands += 1
          }
        }
      }
    }
    // Keep shell exit codes in the expandable details only.
    failureLabel = kind != .shell && failures > 0 ? "\(failures) 次失败" : nil
    if let last = active.last {
      let action = last.activity?.title == "cua_repl · js" ? "操作界面" : last.activityTitle
      live = "正在" + action + (active.count > 1 ? " 等 \(active.count) 项" : "") + "…"
    }
    var parts = [String]()
    switch kind {
    case .shell:
      let reads = paths.count + unnamedReads
      if reads > 0 { parts.append("读取了 \(reads) 个文件") }
      if searches > 0 { parts.append("搜索了 \(searches) 次") }
      if lists > 0 { parts.append("浏览目录 \(lists) 次") }
      if commands > 0 { parts.append("执行了 \(commands) 条命令") }
      icon = reads + searches + lists > 0 ? "book" : "terminal"
    case .image:
      if done > 0 { parts.append("查看了 \(done) 张图片") }
      icon = "photo.on.rectangle"
    case .edit:
      if !edited.isEmpty {
        parts.append("修改了 \(edited.count) 个文件")
      } else if done > 0 {
        parts.append("完成了 \(done) 次文件变更")
      }
      icon = "square.and.pencil"
    case .web:
      #if LEGACY_WEB_SEARCH
        if done > 0 { parts.append("搜索了 \(done) 次网页") }
      #else
        if webSearches > 0 {
          let batch = queries > webSearches ? "（\(queries) 条查询）" : ""
          parts.append("网页搜索 \(webSearches) 次" + batch)
        }
        if opened > 0 { parts.append("打开网页 \(opened) 次") }
        if finds > 0 { parts.append("页内查找 \(finds) 次") }
        let other = done - webSearches - opened - finds
        if other > 0 { parts.append("浏览网页 \(other) 次") }
      #endif
      icon = "globe"
    case .plan:
      if done > 0 { parts.append("已更新计划") }
      icon = "checklist"
    #if !LEGACY_COLLABORATION
    case .collaboration:
      // One agent can emit several events. Count records, never infer the
      // number of agents or mark a whole group done from a single wait.
      icon = "person.2"
      let settled = records.count - active.count
      if settled > 0, let last = records.last(where: { !running || $0.activity?.state != .active }) {
        parts.append(settled == 1 ? last.activityTitle : "\(settled) 条子代理动态 · \(last.activityTitle)")
      }
      unknown = 0
    #endif
    #if !LEGACY_REVIEW
    case .review:
      icon = records[0].activityIcon
      parts = records.map(\.activityTitle)
      unknown = 0
    #endif
    case .other:
      if done > 0 {
        parts.append(
          done == 1 && records.count == 1 ? records[0].activityTitle : "完成了 \(done) 次工具调用")
      }
      icon = records.first?.activityIcon ?? "wrench.and.screwdriver"
    }
    if unknown > 0 {
      parts.append(kind == .image ? "\(unknown) 次图片查看" : "\(unknown) 次工具调用")
    }
    if parts.isEmpty && live == nil {
      if kind == .shell && failures > 0 {
        parts.append("命令记录")
      } else {
        parts.append(records.count == 1 ? records[0].activityTitle : "\(records.count) 次工具调用")
      }
    }
    title = parts.joined(separator: "，")
  }
}

// Only completed image tools get this resolver. Markdown and project
// navigation continue to use ProjectReader with the workspace root alone.
struct ViewedImageSource: Hashable, Sendable {
  let itemID: String
  let path: String
}

#if !HISTORY_OFFLINE
extension ViewedImageSource {
  static func generated(_ line: Line, thread: String) -> Self? {
    guard line.label == "imageGeneration", line.activity?.state == .done,
      let slash = line.id.firstIndex(of: "/") else { return nil }
    let item = String(line.id[line.id.index(after: slash)...])
    let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
    guard [thread, item].allSatisfy({ !$0.isEmpty && $0.unicodeScalars.allSatisfy(allowed.contains) })
    else { return nil }
    let home = ProcessInfo.processInfo.environment["CODEX_HOME"]
      ?? NSHomeDirectory() + "/.codex"
    let root = URL(fileURLWithPath: home).appendingPathComponent("generated_images")
      .appendingPathComponent(thread)
    let saved = line.activity?.paths.first
    let name = saved.map { ($0 as NSString).lastPathComponent } ?? item + ".png"
    let path = root.appendingPathComponent(name).path
    guard saved == nil || saved == path else { return nil }
    return Self(itemID: line.id, path: path)
  }

  enum Failure: String, Error {
    case outside = "超出预览范围"
    case missing = "文件不可用"
    case large = "图片过大"
    case invalid = "图片无法解码"
  }

  func key(_ project: String, embeddedID: UUID? = nil) -> String {
    let file = ["activity", project, itemID, path].joined(separator: "\0")
    // An embedded correction can share the exact tool ID and fallback path
    // of a saved file. Keep file snapshots reusable, and payloads distinct.
    guard let embeddedID else { return file }
    return file + "\0embedded\0" + embeddedID.uuidString
  }

  func read(project: String, temporary: URL = FileManager.default.temporaryDirectory) throws -> Data
  {
    let name: String
    if let url = URL(string: path), url.scheme != nil {
      guard url.isFileURL, url.host?.isEmpty != false else { throw Failure.outside }
      name = url.path
    } else {
      name = path
    }
    guard !name.isEmpty, !name.contains("\0"),
      Picture.extensions.contains((name as NSString).pathExtension.lowercased())
    else { throw Failure.invalid }
    let workspace =
      project.isEmpty
      ? nil : ProjectReader.local(name, root: URL(fileURLWithPath: project, isDirectory: true))
    let file: URL
    if let workspace {
      file = workspace
    } else if (name as NSString).isAbsolutePath, temporary.path != "/",
      let temp = ProjectReader.local(name, root: temporary)
    {
      file = temp
    } else if name.hasPrefix("/tmp/") || name.hasPrefix("/private/tmp/"),
      let local = ProjectReader.local(name, root: URL(fileURLWithPath: "/private/tmp")),
      local.path == URL(fileURLWithPath: name).standardizedFileURL.path
    {
      file = local
    } else {
      throw Failure.outside
    }
    guard Picture.extensions.contains(file.pathExtension.lowercased()) else {
      throw Failure.invalid
    }
    let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { throw Failure.missing }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
      workspace != nil || info.st_uid == getuid()
    else { throw Failure.missing }
    let limit = 32_000_000
    guard info.st_size < limit else { throw Failure.large }
    guard let data = try? handle.read(upToCount: Int(info.st_size)), data.count == info.st_size
    else {
      throw Failure.missing
    }
    return data
  }

  @MainActor func load(project: String, priority: ScrollPriority? = nil) async throws -> NSImage {
    // Preserve a bounded preview for this tool call if its temp file is
    // removed. A later call reusing the same path gets its own snapshot.
    let key = key(project)
    if let cached = ThumbnailStore.lookup(key) { return cached }
    try await priority?.waitForIdle()
    let bytes = try await Task.detached(priority: .utility) {
      try read(project: project)
    }.value
    try Task.checkCancellation()
    guard let image = await ThumbnailStore.decode(bytes, key: key, pixels: 1440, priority: priority) else {
      throw Failure.invalid
    }
    return image
  }
}

struct ViewedImage: View {
  @Environment(\.feedPriority) private var priority
  let source: ViewedImageSource
  let project: String
  var outputWidth: CGFloat? = nil
  var embedded: Attachment? = nil
  @State private var image: NSImage?
  @State private var failure: ViewedImageSource.Failure?
  @State private var attempt = 0
  var siblings: [ViewedImageSource] = []
  @State private var preview: ToolGallery?
  var body: some View {
    let name = (source.path as NSString).lastPathComponent
    Button {
      if let image {
        preview = ToolGallery(id: source, initial: image, sources: siblings.isEmpty ? [source] : siblings)
      } else {
        failure = nil
        attempt += 1
      }
    } label: {
      ZStack {
        RoundedRectangle(cornerRadius: 10).fill(.primary.opacity(0.035))
        if let image {
          Image(nsImage: image).resizable().scaledToFit()
        } else if let failure {
          VStack(spacing: 4) {
            Image(systemName: "arrow.clockwise")
            Text(failure.rawValue)
            Text(verbatim: name).lineLimit(1).truncationMode(.middle)
          }.font(.caption2).padding(5).foregroundStyle(.secondary)
        } else {
          ProgressView().controlSize(.small)
        }
      }.frame(width: outputWidth ?? 94, height: outputWidth.map { $0 * 0.625 } ?? 78).clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.10)))
        .contentShape(Rectangle())
    }.buttonStyle(.plain).disabled(image == nil && failure == nil)
      .accessibilityLabel((failure == nil ? "查看图片 " : "重试加载图片 ") + name)
      .help((failure.map { $0.rawValue + "，点按重试 · " } ?? "") + source.path)
      .task(id: attempt) {
        guard image == nil else { return }
        do {
          let result: NSImage
          let gate = attempt == 0 ? priority : nil
          if let embedded {
            guard let decoded = await ThumbnailStore.decode(embedded.data, key: source.key(project, embeddedID: embedded.id),
              pixels: 1440, priority: gate)
            else { throw ViewedImageSource.Failure.invalid }
            result = decoded
          } else {
            result = try await source.load(project: project, priority: gate)
          }
          guard !Task.isCancelled else { return }
          failure = nil
          image = result
        } catch {
          if !Task.isCancelled { failure = error as? ViewedImageSource.Failure ?? .invalid }
        }
      }
      .sheet(item: $preview) { group in
        ToolGalleryPreview(gallery: group, project: project, index: group.sources.firstIndex(of: group.id) ?? 0)
      }
  }
}

// Keep a snapshot of the group the user opened. New tool results must not
// change the position of the displayed image while the sheet is open.
private struct ToolGallery: Identifiable {
  let id: ViewedImageSource
  let initial: NSImage
  let sources: [ViewedImageSource]
}

private struct ToolGalleryPreview: View {
  let gallery: ToolGallery
  let project: String
  @State var index: Int
  @State private var loaded: (ViewedImageSource, NSImage?)?

  var body: some View {
    let source = gallery.sources[index]
    let current = source == gallery.id ? gallery.initial : loaded?.0 == source ? loaded?.1 : nil
    let name = (source.path as NSString).lastPathComponent
    let title = gallery.sources.count == 1 ? name : "\(name)   ·   \(index + 1) / \(gallery.sources.count)"
    ImagePreview(image: current, title: title,
      previous: index > 0 ? { index -= 1 } : nil,
      next: index + 1 < gallery.sources.count ? { index += 1 } : nil,
      loading: current == nil && loaded?.0 != source)
      .id(index)
      .task(id: index) {
        guard source != gallery.id else { return }
        let result = try? await source.load(project: project)
        if !Task.isCancelled { loaded = (source, result) }
      }
  }
}

private struct PreviewControl: ButtonStyle {
  var circular = false
  @Environment(\.isEnabled) private var enabled
  @State private var hovering = false

  func makeBody(configuration: Configuration) -> some View {
    let fill = configuration.isPressed ? 0.20 : hovering ? 0.12 : 0.0
    return configuration.label
      .labelStyle(.iconOnly)
      .font(.system(size: 15, weight: .medium))
      .frame(minWidth: 32, minHeight: 32)
      .foregroundStyle(.primary.opacity(enabled ? (hovering ? 1 : 0.78) : 0.28))
      .background {
        if circular {
          ChromeSurface(Circle(), interactive: true)
            .overlay(Circle().fill(.primary.opacity(enabled ? fill : 0)))
        } else {
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(.primary.opacity(enabled ? fill : 0))
        }
      }
      .contentShape(Rectangle())
      .onHover { hovering = $0 }
  }
}

// Keep the document at its fitted size. AppKit then magnifies around the
// pointer and handles two-axis wheel scrolling without resizing the sheet.
private struct PreviewImage: NSViewRepresentable {
  let image: NSImage
  let size: CGSize
  let rotation: Int
  let minimum: CGFloat
  let maximum: CGFloat
  @Binding var zoom: CGFloat

  final class Clip: NSClipView {
    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
      var rect = super.constrainBoundsRect(proposed)
      guard let frame = documentView?.frame else { return rect }
      if rect.width > frame.width { rect.origin.x = frame.midX - rect.width / 2 }
      if rect.height > frame.height { rect.origin.y = frame.midY - rect.height / 2 }
      return rect
    }
  }

  final class Scroll: NSScrollView {
    var zoomChanged: ((CGFloat) -> Void)?
    private var anchor: (point: NSPoint, location: NSPoint)?

    func place(_ point: NSPoint, at location: NSPoint) {
      let current = contentView.convert(location, from: nil)
      let proposed = contentView.bounds.offsetBy(dx: point.x - current.x, dy: point.y - current.y)
      contentView.scroll(to: contentView.constrainBoundsRect(proposed).origin)
      reflectScrolledClipView(contentView)
    }

    func zoom(to value: CGFloat, around point: NSPoint, at target: NSPoint? = nil) {
      let location = target ?? contentView.convert(point, to: nil)
      setMagnification(min(maxMagnification, max(minMagnification, value)), centeredAt: point)
      // When scroll bars occupy layout space, appearing or disappearing
      // also shifts the clip view's origin relative to the pointer.
      layoutSubtreeIfNeeded()
      place(point, at: location)
      if let documentView { window?.invalidateCursorRects(for: documentView) }
    }

    override func magnify(with event: NSEvent) {
      if event.phase == .began || anchor == nil {
        // An axis may be centered until it fills the viewport. Keep
        // the original focus even as that boundary is crossed.
        anchor = (contentView.convert(event.locationInWindow, from: nil), event.locationInWindow)
      }
      if let anchor, event.magnification != 0 {
        zoom(to: magnification * (1 + event.magnification), around: anchor.point, at: anchor.location)
        zoomChanged?(magnification)
      }
      if event.phase == .ended || event.phase == .cancelled || event.phase.isEmpty { anchor = nil }
    }
  }

  final class Canvas: NSView {
    var image: NSImage?
    var rotation = 0
    private var drag: NSPoint?

    override func draw(_ dirtyRect: NSRect) {
      guard let image else { return }
      NSGraphicsContext.saveGraphicsState()
      defer { NSGraphicsContext.restoreGraphicsState() }
      let transform = NSAffineTransform()
      transform.translateX(by: bounds.midX, yBy: bounds.midY)
      transform.rotate(byDegrees: -CGFloat(rotation) * 90)
      transform.concat()
      let width = rotation.isMultiple(of: 2) ? bounds.width : bounds.height
      let height = rotation.isMultiple(of: 2) ? bounds.height : bounds.width
      image.draw(in: NSRect(x: -width / 2, y: -height / 2, width: width, height: height))
    }

    override func resetCursorRects() {
      if !visibleRect.contains(bounds) {
        addCursorRect(visibleRect, cursor: drag == nil ? .openHand : .closedHand)
      }
    }

    override func mouseDown(with event: NSEvent) {
      guard let scroll = enclosingScrollView as? Scroll else { return }
      let point = scroll.contentView.convert(event.locationInWindow, from: nil)
      if event.clickCount == 2 {
        scroll.zoom(to: scroll.magnification == 1 ? 2 : 1, around: point)
        scroll.zoomChanged?(scroll.magnification)
      } else {
        drag = point
        window?.invalidateCursorRects(for: self)
      }
    }

    override func mouseDragged(with event: NSEvent) {
      guard let drag, let scroll = enclosingScrollView as? Scroll else { return }
      scroll.place(drag, at: event.locationInWindow)
    }

    override func mouseUp(with event: NSEvent) {
      drag = nil
      window?.invalidateCursorRects(for: self)
    }
  }

  func makeNSView(context: Context) -> Scroll {
    let scroll = Scroll()
    scroll.contentView = Clip()
    scroll.drawsBackground = false
    scroll.automaticallyAdjustsContentInsets = false
    scroll.usesPredominantAxisScrolling = false
    scroll.autohidesScrollers = true
    scroll.hasHorizontalScroller = true
    scroll.hasVerticalScroller = true
    scroll.documentView = Canvas()
    return scroll
  }

  func updateNSView(_ scroll: Scroll, context: Context) {
    guard let canvas = scroll.documentView as? Canvas else { return }
    scroll.zoomChanged = { [binding = $zoom] in binding.wrappedValue = $0 }
    if canvas.image !== image || canvas.rotation != rotation || canvas.frame.size != size {
      canvas.image = image
      canvas.rotation = rotation
      canvas.setFrameSize(size)
      canvas.needsDisplay = true
    }
    scroll.minMagnification = minimum
    scroll.maxMagnification = maximum
    if zoom != scroll.magnification {
      let visible = scroll.contentView.bounds
      scroll.zoom(to: zoom, around: NSPoint(x: visible.midX, y: visible.midY))
    }
  }
}

struct ImagePreview: View {
  private var glass = GlassMode()
  let image: NSImage?
  let title: String
  var previous: (() -> Void)?
  var next: (() -> Void)?
  var copyPhoto: (() -> Bool)?
  var loading = false
  var failure: String?
  @Environment(\.dismiss) private var dismiss
  @Environment(\.displayScale) private var displayScale
  @State private var zoom: CGFloat = 1
  @State private var rotation = 0
  @State private var saveError: String?

  // Size from the presenting window, never from the image or the sheet itself.
  @State private var panelSize: CGSize = {
    let owner = NSApp.keyWindow?.sheetParent ?? NSApp.mainWindow ?? NSApp.keyWindow
    let available = owner?.contentLayoutRect.size ?? NSScreen.main?.visibleFrame.size ?? CGSize(width: 960, height: 720)
    return CGSize(width: min(1140, max(460, available.width - 78)),
      height: min(900, max(320, available.height - 86)))
  }()

  private func control(_ icon: String, _ name: String, _ action: @escaping () -> Void) -> some View {
    Button(action: action) { Label(name, systemImage: icon) }
      .help(name).accessibilityLabel(name)
  }

  private var divider: some View {
    Rectangle().fill(.primary.opacity(0.14)).frame(width: 1, height: 16).padding(.horizontal, 5)
  }

  private func copy() -> Bool {
    if let copyPhoto { return copyPhoto() }
    guard let image, image.isValid else { return false }
    NSPasteboard.general.clearContents()
    return NSPasteboard.general.writeObjects([image])
  }

  private func save() {
    guard let image, let window = NSApp.keyWindow else { return }
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.png]
    panel.nameFieldStringValue = "Tandem.png"
    panel.beginSheetModal(for: window) { result in
      guard result == .OK, let url = panel.url else { return }
      guard let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        saveError = "图片无法解码。"
        return
      }
      Task {
        do {
          try await Task.detached(priority: .userInitiated) {
            guard let data = NSBitmapImageRep(cgImage: pixels).representation(using: .png, properties: [:])
            else { throw Issue("无法生成 PNG。") }
            try data.write(to: url, options: .atomic)
          }.value
        } catch { saveError = error.localizedDescription }
      }
    }
  }

  var body: some View {
    let size = panelSize
    let area = CGSize(width: size.width - 72, height: size.height - 130)
    let source = image?.size ?? CGSize(width: 1, height: 1)
    let rotated = rotation % 2 != 0
    let bounds = rotated ? CGSize(width: source.height, height: source.width) : source
    let fit = min(area.width / max(1, bounds.width), area.height / max(1, bounds.height))
    let pixels = image?.representations.first?.pixelsWide ?? 0
    let actual = pixels > 0 ? CGFloat(pixels) / max(1, source.width) / displayScale / fit : 1
    let minimum = min(0.25, actual), maximum = max(5, actual)
    VStack(spacing: 0) {
      ZStack {
        Text(verbatim: title).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
          .lineLimit(1).truncationMode(.middle).padding(.horizontal, 106)
        HStack {
          control("xmark", "关闭预览") { dismiss() }.keyboardShortcut(.cancelAction)
            .buttonStyle(PreviewControl(circular: true))
          Spacer()
          if let rep = image?.representations.first, rep.pixelsWide > 0 {
            Text("\(rep.pixelsWide) × \(rep.pixelsHigh)")
              .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
              .help("预览像素尺寸")
          }
        }.padding(.horizontal, 14)
      }.frame(height: 56)
      if let image {
        PreviewImage(image: image, size: CGSize(width: bounds.width * fit, height: bounds.height * fit),
          rotation: rotation, minimum: minimum, maximum: maximum, zoom: $zoom)
          .frame(width: area.width, height: area.height)
      } else {
        Group {
          if loading { ProgressView().controlSize(.small) }
          else { Label(failure ?? "无法显示图片", systemImage: "photo.badge.exclamationmark").foregroundStyle(.secondary) }
        }.frame(width: area.width, height: area.height)
      }
      HStack(spacing: 6) {
        if previous != nil || next != nil {
          control("arrow.left", "上一张图片") { previous?() }
            .keyboardShortcut(.leftArrow, modifiers: []).disabled(previous == nil)
          control("arrow.right", "下一张图片") { next?() }
            .keyboardShortcut(.rightArrow, modifiers: []).disabled(next == nil)
          divider
        }
        Group {
          control("minus.magnifyingglass", "缩小") { zoom = max(minimum, zoom / 1.5) }
            .keyboardShortcut("-").disabled(zoom <= minimum)
          control("plus.magnifyingglass", "放大") { zoom = min(maximum, zoom * 1.5) }
            .keyboardShortcut("=").disabled(zoom >= maximum)
          Button { zoom = actual } label: {
            Text("1:1").font(.system(size: 11, weight: .semibold))
              .padding(.horizontal, 4).padding(.vertical, 1)
              .overlay(RoundedRectangle(cornerRadius: 3).stroke(lineWidth: 1.3))
          }.keyboardShortcut("1").help("实际像素  ⌘1").accessibilityLabel("实际像素")
          control("arrow.up.left.and.arrow.down.right", "适应窗口") { zoom = 1 }
            .keyboardShortcut("0").disabled(zoom == 1)
          control("rotate.right", "向右旋转预览") { rotation = (rotation + 1) % 4; zoom = 1 }
            .keyboardShortcut("r")
          divider
          ClipboardButton(title: "复制图片", write: copy).keyboardShortcut("c")
          control("square.and.arrow.down", "存储预览为 PNG", save).keyboardShortcut("s")
        }.disabled(image == nil)
      }.padding(.horizontal, 10).padding(.vertical, 6)
        .background { ChromeSurface(Capsule()) }
        .frame(height: 74)
    }
    .buttonStyle(PreviewControl())
    .frame(width: size.width, height: size.height)
    .presentationBackground {
      if glass.needsSolidBackground {
        Color(nsColor: .windowBackgroundColor)
      } else if glass.active {
        Rectangle().fill(.thinMaterial)
      } else {
        Rectangle().fill(.regularMaterial)
      }
    }
    .alert("无法存储图片", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
      Button("好", role: .cancel) {}
    } message: { Text(saveError ?? "") }
  }
}

// Load only document text, never a file URL or a base directory. The report
// can style itself and display embedded screenshots without file read access.
struct OfflineReport: NSViewRepresentable {
  let html: String
  @Binding var failed: Bool

  private static let policy = """
    <!doctype html><meta charset="utf-8">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:; base-uri 'none'; form-action 'none'">
    <meta http-equiv="x-dns-prefetch-control" content="off">
    <style>img, a { -webkit-user-drag: none !important; }</style>
    """

  // Navigation policy doesn't cover subresources. Install the filter before
  // loading any document bytes, including during WebKit's speculative parsing.
  private static let rules = Task { @MainActor in
    try await WKContentRuleListStore.default().compileContentRuleList(
      forIdentifier: "TandemOfflineReport-v1", encodedContentRuleList: """
        [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
         {"trigger":{"url-filter":"^data:image/"},"action":{"type":"ignore-previous-rules"}},
         {"trigger":{"url-filter":"^about:blank"},"action":{"type":"ignore-previous-rules"}}]
        """)
  }

  final class Page: WKWebView, WKNavigationDelegate {
    var onFailure: (() -> Void)?
    var pendingLoad: Task<Void, Never>?
    private var initial = true

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
      guard action.targetFrame?.isMainFrame == true, !action.shouldPerformDownload,
        let target = action.request.url?.absoluteString else { return .cancel }
      if initial, action.navigationType == .other, target == "about:blank" {
        initial = false
        return .allow
      }
      return action.navigationType == .linkActivated && target.hasPrefix("about:blank#") ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
      withError error: Error) { onFailure?() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!,
      withError error: Error) { onFailure?() }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { onFailure?() }
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) { menu.removeAllItems() }
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { [] }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { false }
  }

  func makeNSView(context: Context) -> Page {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.defaultWebpagePreferences.allowsContentJavaScript = false
    config.preferences.javaScriptCanOpenWindowsAutomatically = false
    let page = Page(frame: .zero, configuration: config)
    page.navigationDelegate = page
    page.allowsLinkPreview = false
    page.allowsMagnification = true
    page.onFailure = { failed = true }
    page.pendingLoad = Task { @MainActor [weak page, html] in
      guard let rules = try? await Self.rules.value else { page?.onFailure?(); return }
      guard let page, !Task.isCancelled else { return }
      page.configuration.userContentController.add(rules)
      page.loadHTMLString(Self.policy + html, baseURL: nil)
    }
    return page
  }

  func updateNSView(_ view: Page, context: Context) {}
  static func dismantleNSView(_ view: Page, coordinator: ()) {
    view.pendingLoad?.cancel()
    view.onFailure = nil
    view.navigationDelegate = nil
    view.stopLoading()
  }
}

struct SourceExcerpt: Equatable {
  let text: String
  let firstLine: Int
  let lastLine: Int
}

struct SourcePreview: View {
  let text: String
  let line: Int?
  let column: Int?
  @Binding var selection: SourceExcerpt?
  @State private var document: Document?

  // Canonically equivalent strings can have different TextKit offsets.
  private struct Input: Equatable {
    let text: String
    static func == (a: Input, b: Input) -> Bool { SourceText.identical(a.text, b.text) }
  }

  var body: some View {
    let input = Input(text: text)
    Group {
      if let document, document.input == input {
        VStack(spacing: 0) {
          if let line, !(1...document.rows.count).contains(line) {
            Label("第 \(line) 行不存在，当前文件共 \(document.rows.count) 行", systemImage: "info.circle")
              .font(.callout).foregroundStyle(.secondary).padding(.vertical, 8)
            Divider()
          }
          Reader(document: document, line: line, column: column, selection: $selection)
            .id(ObjectIdentifier(document))
        }
      } else { ProgressView().controlSize(.small) }
    }
    .task(id: input) {
      guard document?.input != input else { return }
      selection = nil
      let prepared = await Document.prepare(input, style: ReadingPreferences.shared.style)
      if !Task.isCancelled { document = prepared }
    }
  }

  // Build an isolated TextKit network off the main thread. Hand it over
  // once, with the exact line positions for fallback fonts and CRLF.
  private final class Document {
    let input: Input
    let storage = NSTextStorage()
    let manager = NSLayoutManager()
    let container = NSTextContainer(containerSize: NSSize(width: 10_000_000, height: CGFloat.greatestFiniteMagnitude))
    let font: NSFont
    private(set) var rows = [(offset: Int, y: CGFloat)]()
    private(set) var size = NSSize.zero

    static func prepare(_ input: Input, style: ReadingStyle) async -> sending Document {
      Document(input, style: style)
    }

    private init(_ input: Input, style: ReadingStyle) {
      self.input = input
      font = style.mono()
      let paragraph = NSMutableParagraphStyle()
      paragraph.lineSpacing = style.codeGap
      paragraph.tabStops = []
      paragraph.defaultTabInterval = ("    " as NSString).size(withAttributes: [.font: font]).width
      storage.setAttributedString(NSAttributedString(string: input.text, attributes: [
        .font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph, .ligature: 0,
      ]))
      manager.backgroundLayoutEnabled = false
      container.widthTracksTextView = false
      container.heightTracksTextView = false
      container.lineFragmentPadding = 0
      storage.addLayoutManager(manager)
      manager.addTextContainer(container)
      for token in RichReply.tokens(input.text) {
        manager.addTemporaryAttribute(.foregroundColor, value: token.color, forCharacterRange: token.range)
      }
      guard !Task.isCancelled else { return }
      manager.ensureLayout(for: container)
      guard !Task.isCancelled else { return }
      let source = input.text as NSString
      manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) {
        rect, used, _, glyphs, _ in
        self.size.width = max(self.size.width, ceil(used.maxX))
        let offset = self.manager.characterIndexForGlyph(at: glyphs.location)
        // A soft wrap at TextKit's width limit still belongs to this line.
        if offset == 0 || CharacterSet.newlines.contains(UnicodeScalar(source.character(at: offset - 1)) ?? " ") {
          self.rows.append((offset, rect.minY))
        }
      }
      if rows.isEmpty || (input.text.last?.isNewline == true && manager.extraLineFragmentTextContainer === container) {
        rows.append((source.length, manager.extraLineFragmentRect.minY))
      }
      size.height = ceil(manager.usedRect(for: container).height)
    }

    func lastRow(where before: ((offset: Int, y: CGFloat)) -> Bool) -> Int {
      var low = 0, high = rows.count
      while low < high {
        let mid = (low + high) / 2
        if before(rows[mid]) { low = mid + 1 } else { high = mid }
      }
      return max(0, low - 1)
    }

    func excerpt(_ range: NSRange) -> SourceExcerpt? {
      guard range.length > 0, range.location != NSNotFound, NSMaxRange(range) <= storage.length else { return nil }
      return SourceExcerpt(text: storage.mutableString.substring(with: range),
        firstLine: lastRow { $0.offset <= range.location } + 1,
        lastLine: lastRow { $0.offset < NSMaxRange(range) } + 1)
    }

    func offset(row: Int, column: Int?) -> Int {
      let start = rows[row].offset
      guard let column, column > 1, start < storage.length else { return start }
      var end = 0
      storage.mutableString.getLineStart(nil, end: nil, contentsEnd: &end, for: NSRange(location: start, length: 0))
      let line = storage.mutableString.substring(with: NSRange(location: start, length: end - start))
      let index = line.index(line.startIndex, offsetBy: column - 1, limitedBy: line.endIndex) ?? line.endIndex
      return start + index.utf16Offset(in: line)
    }

    func band(row: Int, width: CGFloat) -> NSRect {
      let y = rows[row].y
      let next = row + 1 < rows.count ? rows[row + 1].y : size.height
      return NSRect(x: 0, y: y, width: width, height: next - y)
    }
  }

  private final class Editor: NSTextView {
    var document: Document?
    var target: Int?
    var marker: CGFloat?

    func fit(_ size: NSSize) {
      guard let document else { return }
      let next = NSSize(width: max(size.width, document.size.width + 2 * textContainerInset.width),
        height: max(size.height, document.size.height + 2 * textContainerInset.height))
      if next != frame.size { setFrameSize(next) }
    }

    override func drawBackground(in rect: NSRect) {
      super.drawBackground(in: rect)
      guard let target, let document else { return }
      let band = document.band(row: target, width: bounds.width).offsetBy(dx: 0, dy: textContainerOrigin.y)
      guard band.intersects(rect) else { return }
      NSColor.controlAccentColor.withAlphaComponent(0.10).setFill()
      band.intersection(rect).fill()
      if let marker, marker + 1 > rect.minX, marker - 1 < rect.maxX {
        NSColor.controlAccentColor.setFill()
        NSRect(x: marker - 1, y: band.minY, width: 2, height: band.height).intersection(rect).fill()
      }
    }

    override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
      if type == .string, selectedRanges.count == 1, let excerpt = document?.excerpt(selectedRange()) {
        return pasteboard.setString(excerpt.text, forType: type)
      }
      return super.writeSelection(to: pasteboard, type: type)
    }
  }

  private final class Gutter: NSRulerView {
    override var isFlipped: Bool { true }
    override func draw(_ dirty: NSRect) {
      guard let view = clientView as? Editor, let document = view.document else { return }
      let origin = convert(view.textContainerOrigin, from: view)
      NSColor.textBackgroundColor.setFill()
      dirty.fill()
      let start = document.lastRow { $0.y + origin.y <= dirty.minY }
      for row in start..<document.rows.count {
        let band = document.band(row: row, width: bounds.width).offsetBy(dx: 0, dy: origin.y)
        if band.minY >= dirty.maxY { break }
        let active = view.target == row
        if active {
          NSColor.controlAccentColor.withAlphaComponent(0.10).setFill()
          band.fill()
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: document.font,
          .foregroundColor: active ? NSColor.controlAccentColor : NSColor.secondaryLabelColor]
        let value = String(row + 1) as NSString
        value.draw(at: NSPoint(x: bounds.width - 10 - value.size(withAttributes: attributes).width,
          y: band.minY), withAttributes: attributes)
      }
      NSColor.separatorColor.setFill()
      NSRect(x: bounds.width - 1, y: dirty.minY, width: 1, height: dirty.height).fill()
    }
  }

  private final class Scroll: NSScrollView, NSTextViewDelegate {
    var selection: Binding<SourceExcerpt?>?
    private var escape: Any?
    private var pending = false
    private var viewport = NSSize.zero
    private var position: (line: Int?, column: Int?)?

    func jump(line: Int?, column: Int?) {
      if let position, position == (line, column) { return }
      position = (line, column)
      pending = true
      needsLayout = true
    }

    override func reflectScrolledClipView(_ clip: NSClipView) {
      super.reflectScrolledClipView(clip)
      if viewport != clip.bounds.size {
        viewport = clip.bounds.size
        needsLayout = true
      }
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if let escape { NSEvent.removeMonitor(escape); self.escape = nil }
      guard window != nil else { return }
      needsLayout = true
      // Let Escape close the native find bar before SwiftUI handles the
      // enclosing sheet's cancel shortcut. Never consume an IME cancellation.
      escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        guard let self, let window = self.window, event.window === window,
          self.isFindBarVisible, event.keyCode == 53,
          (window.firstResponder as? NSTextView)?.hasMarkedText() != true,
          self.performKeyEquivalent(with: event)
        else { return event }
        return nil
      }
    }

    func textViewDidChangeSelection(_ notification: Notification) {
      guard let editor = documentView as? Editor else { return }
      selection?.wrappedValue = editor.selectedRanges.count == 1 ? editor.document?.excerpt(editor.selectedRange()) : nil
    }

    override func layout() {
      super.layout()
      guard let view = documentView as? Editor, let document = view.document, !contentView.bounds.isEmpty else { return }
      // Overlay rulers occupy the clip view's left inset. Starting at x = 0
      // would hide the first few columns underneath the line numbers.
      let inset = contentView.contentInsets
      let width = contentSize.width - inset.left - inset.right
      let height = contentSize.height - inset.top - inset.bottom
      view.fit(NSSize(width: width, height: height))
      guard pending, let position, let window else { return }
      pending = false
      view.target = nil
      view.marker = nil
      if let line = position.line, (1...document.rows.count).contains(line) {
        view.target = line - 1
        let offset = document.offset(row: line - 1, column: position.column)
        view.setSelectedRange(NSRange(location: offset, length: 0))
        if let column = position.column, column > 0 {
          let manager = document.manager
          var x: CGFloat = 0
          if offset < document.storage.length {
            x = manager.location(forGlyphAt: manager.glyphIndexForCharacter(at: offset)).x
          } else if offset > document.rows[line - 1].offset {
            x = manager.lineFragmentUsedRect(forGlyphAt: manager.numberOfGlyphs - 1, effectiveRange: nil).maxX
          }
          view.marker = view.textContainerOrigin.x + x
        }
      } else {
        view.setSelectedRange(NSRange(location: 0, length: 0))
      }
      view.needsDisplay = true
      verticalRulerView?.needsDisplay = true
      window.makeFirstResponder(view)
      let x = max(0, (view.marker ?? 0) - width / 2) - inset.left
      let y = view.target.map { document.band(row: $0, width: width).midY + view.textContainerOrigin.y } ?? 0
      var rect = contentView.bounds
      rect.origin = NSPoint(x: x, y: max(0, y - height / 2) - inset.top)
      contentView.scroll(to: contentView.constrainBoundsRect(rect).origin)
      reflectScrolledClipView(contentView)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
      let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
      let action: NSTextFinder.Action
      switch (event.charactersIgnoringModifiers?.lowercased(), flags) {
      case ("f", .command): action = .showFindInterface
      case ("g", .command): action = .nextMatch
      case ("g", [.command, .shift]): action = .previousMatch
      case ("\u{1b}", []) where isFindBarVisible: action = .hideFindInterface
      default: return super.performKeyEquivalent(with: event)
      }
      let item = NSMenuItem()
      item.tag = action.rawValue
      documentView?.performTextFinderAction(item)
      return true
    }
  }

  private struct Reader: NSViewRepresentable {
    let document: Document
    let line: Int?
    let column: Int?
    @Binding var selection: SourceExcerpt?

    func makeNSView(context: Context) -> Scroll {
      let scroll = Scroll()
      scroll.automaticallyAdjustsContentInsets = false
      scroll.hasVerticalScroller = true
      scroll.hasHorizontalScroller = true
      scroll.autohidesScrollers = true
      let view = Editor(frame: .zero, textContainer: document.container)
      view.document = document
      view.isEditable = false
      view.isSelectable = true
      view.isHorizontallyResizable = false
      view.isVerticallyResizable = false
      view.textContainerInset = NSSize(width: 12, height: 14)
      view.usesFindBar = true
      view.isIncrementalSearchingEnabled = true
      view.setAccessibilityLabel("源码")
      let gutter = Gutter(scrollView: scroll, orientation: .verticalRuler)
      gutter.clipsToBounds = true
      gutter.clientView = view
      gutter.ruleThickness = max(44, ceil((String(document.rows.count) as NSString)
        .size(withAttributes: [.font: document.font]).width) + 24)
      view.fit(.zero)
      scroll.documentView = view
      scroll.verticalRulerView = gutter
      scroll.hasVerticalRuler = true
      scroll.rulersVisible = true
      view.delegate = scroll
      return scroll
    }

    func updateNSView(_ scroll: Scroll, context: Context) {
      scroll.selection = $selection
      scroll.jump(line: line, column: column)
    }
  }
}

// Only draw page content from the in-memory snapshot. There is no PDF viewer
// to run document actions, follow annotations or open external resources.
private actor PDFPages {
  private let document: CGPDFDocument
  let ratios: [CGFloat]

  enum Failure: String, LocalizedError {
    case damaged = "无法读取 PDF，文件可能已损坏"
    case locked = "PDF 已加密，无法预览"
    var errorDescription: String? { rawValue }
  }

  private static func size(of page: CGPDFPage) -> CGSize {
    let box = page.getBoxRect(.cropBox).intersection(page.getBoxRect(.mediaBox))
    return page.rotationAngle.isMultiple(of: 180) ? box.size : CGSize(width: box.height, height: box.width)
  }

  init(data: Data) throws {
    guard let provider = CGDataProvider(data: data as CFData), let document = CGPDFDocument(provider)
    else { throw Failure.damaged }
    guard document.isUnlocked else { throw Failure.locked }
    let count = document.numberOfPages
    guard count > 0 else { throw Failure.damaged }
    self.document = document
    // Store only layout metrics. Never allocate a bitmap using the PDF's own dimensions.
    var ratios = [CGFloat]()
    for number in 1...count {
      try Task.checkCancellation()
      guard let page = document.page(at: number) else { throw Failure.damaged }
      let size = Self.size(of: page)
      guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { throw Failure.damaged }
      ratios.append(min(16, max(1 / 16, size.height / size.width)))
    }
    self.ratios = ratios
  }

  func draw(_ index: Int, size: CGSize) -> CGImage? {
    guard !Task.isCancelled, let page = document.page(at: index + 1),
      size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return nil }
    // Limit each visible page to 16 MiB, including at high zoom on Retina.
    let factor = min(1, 4096 / max(size.width, size.height), sqrt(4_194_304 / (size.width * size.height)))
    let width = max(1, Int(size.width * factor)), height = max(1, Int(size.height * factor))
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
    let rect = CGRect(x: 0, y: 0, width: width, height: height)
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(rect)
    // getDrawingTransform alone never enlarges a page. Scale the context first.
    let original = Self.size(of: page)
    let fit = min(rect.width / original.width, rect.height / original.height)
    guard fit > 0, fit.isFinite else { return nil }
    context.translateBy(x: (rect.width - original.width * fit) / 2, y: (rect.height - original.height * fit) / 2)
    context.scaleBy(x: fit, y: fit)
    let box = CGRect(origin: .zero, size: original)
    context.clip(to: box)
    context.concatenate(page.getDrawingTransform(.cropBox, rect: box, rotate: 0, preserveAspectRatio: true))
    context.drawPDFPage(page)
    return context.makeImage()
  }
}

private struct PDFSheet: View {
  let pages: PDFPages
  let index: Int
  let size: CGSize
  @Environment(\.displayScale) private var scale
  @State private var image: CGImage?
  @State private var failed = false

  var body: some View {
    let pixels = CGSize(width: size.width * scale, height: size.height * scale)
    ZStack {
      Color.white
      if let image {
        Image(decorative: image, scale: 1).resizable()
      } else if failed {
        Text("此页无法显示").foregroundStyle(.black)
      } else {
        ProgressView().controlSize(.small)
      }
    }
    .frame(width: size.width, height: size.height)
    .clipped()
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(failed ? "第 \(index + 1) 页无法显示" : "第 \(index + 1) 页")
    .task(id: pixels) {
      let result = await pages.draw(index, size: pixels)
      guard !Task.isCancelled else { return }
      image = result
      failed = result == nil
    }
    .onDisappear { image = nil }
  }
}

struct PDFPreview: View {
  let data: Data
  @State private var pages: PDFPages?
  @State private var failure: String?
  @State private var page: Int?
  @State private var zoom: CGFloat = 1

  private static let steps: [CGFloat] = [0.5, 0.67, 0.8, 1, 1.25, 1.5, 2, 2.5, 3, 4]
  private var index: Int { page ?? 0 }
  private func zoomIn() { zoom = Self.steps.first { $0 > zoom } ?? zoom }
  private func zoomOut() { zoom = Self.steps.last { $0 < zoom } ?? zoom }

  private func controls(_ count: Int) -> some View {
    HStack(spacing: 4) {
      Button("上一页", systemImage: "chevron.up") { page = max(0, index - 1) }
        .keyboardShortcut(.leftArrow, modifiers: []).disabled(index <= 0).help("上一页  ←")
      Text("\(index + 1) / \(count)").accessibilityLabel("第 \(index + 1) 页，共 \(count) 页")
      Button("下一页", systemImage: "chevron.down") { page = min(count - 1, index + 1) }
        .keyboardShortcut(.rightArrow, modifiers: []).disabled(index + 1 >= count).help("下一页  →")
      Divider().frame(height: 16).padding(.horizontal, 6)
      Button("缩小", systemImage: "minus.magnifyingglass", action: zoomOut)
        .keyboardShortcut("-").disabled(zoom <= 0.5).help("缩小  ⌘−")
      Text("\(Int((zoom * 100).rounded()))%").frame(width: 44).help("相对于适应宽度的缩放比例")
      Button("放大", systemImage: "plus.magnifyingglass", action: zoomIn)
        .keyboardShortcut("=").disabled(zoom >= 4).help("放大  ⌘+")
      Button("适应宽度", systemImage: "arrow.left.and.right") { zoom = 1 }
        .keyboardShortcut("0").disabled(zoom == 1).help("适应宽度  ⌘0")
    }
    .font(.system(size: 12).monospacedDigit())
    .buttonStyle(PreviewControl())
    .frame(height: 44)
    .background {
      Button("放大", action: zoomIn).keyboardShortcut("+")
        .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
    }
  }

  var body: some View {
    Group {
      if let pages {
        VStack(spacing: 0) {
          GeometryReader { area in
            // Reserve the non-overlay scrollbar so fit-to-width never scrolls sideways.
            let available = max(1, area.size.width - 18)
            let width = max(1, available - 24) * zoom
            ScrollView([.horizontal, .vertical]) {
              LazyVStack(spacing: 12) {
                ForEach(pages.ratios.indices, id: \.self) { index in
                  PDFSheet(pages: pages, index: index,
                    size: CGSize(width: width, height: width * pages.ratios[index]))
                }
              }
              .scrollTargetLayout()
              .padding(12)
              .frame(minWidth: available, alignment: .top)
            }
            .scrollPosition(id: $page, anchor: .top)
            .background(Color(nsColor: .underPageBackgroundColor))
          }
          Divider()
          controls(pages.ratios.count)
        }.id(ObjectIdentifier(pages))
      } else if let failure {
        Label(failure, systemImage: "doc.badge.ellipsis").foregroundStyle(.secondary)
      } else {
        ProgressView().controlSize(.small).accessibilityLabel("正在加载 PDF")
      }
    }.task(id: data) {
      pages = nil
      failure = nil
      page = nil
      zoom = 1
      do {
        pages = try await readProject { [data] in try PDFPages(data: data) }
      } catch {
        if !Task.isCancelled { failure = error.localizedDescription }
      }
    }
  }
}

struct DocumentPreview: View {
  let document: ReplyDocument
  var chat: Chat? = nil
  var onQuote: () -> Void = {}
  @State private var destination: SourceQuote?
  @State private var selection: SourceExcerpt?
  @State private var quoteFailed = false
  @State private var pdfData: Data?
  @Environment(\.dismiss) private var dismiss
  @State private var source: String?
  @State private var pieces = [String]()
  @State private var failure: String?
  @State private var failedHTML = false
  @State private var size: CGSize = {
    let owner = NSApp.keyWindow?.sheetParent ?? NSApp.mainWindow ?? NSApp.keyWindow
    let available = owner?.contentLayoutRect.size ?? CGSize(width: 960, height: 720)
    return CGSize(width: min(1040, max(340, available.width - 64)),
      height: min(880, max(300, available.height - 82)))
  }()

  @ViewBuilder private func content(_ text: String) -> some View {
    switch document.format {
    case .source:
      SourcePreview(text: text, line: document.line, column: document.column, selection: $selection)
    case .pdf:
      EmptyView() // PDF data never passes through the text decoder.
    case .html:
      OfflineReport(html: text, failed: $failedHTML)
    case .patch:
      DiffText(value: text, wrap: true).padding(16)
    case .markdown:
      let width = min(ReadingPreferences.shared.style.column, size.width - 48)
      ScrollView {
        LazyVStack(alignment: .leading, spacing: ReadingPreferences.shared.style.blockGap) {
          ForEach(pieces.indices, id: \.self) { i in
            RichReply(text: pieces[i], project: document.file.deletingLastPathComponent().path,
              columnWidth: width, chat: chat)
          }
        }.frame(width: width, alignment: .leading).padding(.vertical, 24)
      }
    case .text:
      ScrollView {
        Text(verbatim: text).font(Font(ReadingPreferences.shared.style.mono()))
          .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(20)
      }
    }
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 6) {
        Button("关闭预览", systemImage: "xmark") { dismiss() }
          .buttonStyle(PreviewControl(circular: true)).keyboardShortcut(.cancelAction).help("关闭预览  Esc")
        Text(verbatim: document.file.lastPathComponent)
          .font(.headline).lineLimit(1).truncationMode(.middle).help(document.file.path)
        Spacer(minLength: 0)
        if selection != nil, destination != nil, chat != nil {
          Button("引用选区", systemImage: "quote.bubble") {
            // SwiftUI can retain a key equivalent while the selection changes.
            // Resolve the live binding at invocation, never the first range.
            guard let selection, let destination, let chat else { return }
            guard destination.insert(selection, from: document.file, into: chat) else {
              quoteFailed = true
              return
            }
            onQuote()
            dismiss()
          }.buttonStyle(.borderedProminent).controlSize(.small)
            .keyboardShortcut(.return, modifiers: .command)
            .help("把所选代码和行号添加到当前草稿  ⌘↩")
            .accessibilityIdentifier("preview.quote")
        }
        if let source, !source.isEmpty {
          ClipboardButton(title: "复制原文") { MessageClipboard.copy(source, to: .general) }
            .keyboardShortcut("c", modifiers: [.command, .shift])
        }
        Button("在访达中显示", systemImage: "folder") {
          guard ProjectReader.canBrowse(document.file, root: document.root) else {
            failure = "文件已移动或不再可用"
            return
          }
          NSWorkspace.shared.activateFileViewerSelecting([document.file])
        }.help("在访达中显示")
      }.padding(.horizontal, 14).frame(height: 54).buttonStyle(PreviewControl())
        .background(Color(nsColor: .windowBackgroundColor))
      Divider()
      Group {
        if let failure {
          Label(failure, systemImage: "doc.badge.ellipsis").foregroundStyle(.secondary)
        } else if let pdfData {
          PDFPreview(data: pdfData)
        } else if failedHTML {
          Text("无法加载网页预览，可复制原文或在访达中查看文件").foregroundStyle(.secondary)
        } else if let source {
          if source.isEmpty { Text("空文件").foregroundStyle(.secondary) }
          else { content(source) }
        } else {
          ProgressView().controlSize(.small)
        }
      }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(nsColor: .textBackgroundColor))
    }
    .frame(width: size.width, height: size.height)
    .alert("会话或工作目录已变化，请重新打开文件", isPresented: $quoteFailed) {}
    .task {
      do {
        if let chat { destination = SourceQuote(chat) }
        if document.format == .pdf {
          let data = try await readProject { [document] in
            try ProjectReader.pdf(document.file, root: document.root)
          }
          if !Task.isCancelled { pdfData = data }
          return
        }
        let loaded = try await readProject { [document] in
          let text = try ProjectReader.document(document.file, root: document.root)
          var slices = ReplySlices()
          return (text, document.format == .markdown ? slices.render(text) : [])
        }
        if !Task.isCancelled { (source, pieces) = loaded }
      } catch {
        if !Task.isCancelled { failure = (error as? Issue)?.message ?? "无法读取文件" }
      }
    }
  }
}

struct ActivityStatus: View {
  let activity: ToolActivity?
  let running: Bool
  @ViewBuilder var body: some View {
    switch activity?.state {
    case .failed: Text(activity?.exitCode.map { "失败 · 退出码 \($0)" } ?? "失败").foregroundStyle(.red)
    case .declined: Text("未执行").foregroundStyle(.orange)
    case .done: Image(systemName: "checkmark").font(.caption2).accessibilityLabel("完成")
    case .active: Text(running ? "执行中" : "结果未确认")
    default: EmptyView()
    }
  }
}

@MainActor final class RowMemory {
  #if LEGACY_FILE_EDITS && !LEGACY_TURN_DIFF && !LEGACY_CORE
    // A pre-update core only exposes its latest patch. Keep confirmed matches
    // while this tab is mounted, and fall back to recorded edits on replay.
    private var patchSession = ""
    private var patches = [(turn: String, text: String)]()
    func completedPatch(_ chat: Chat, turn: String) -> String? {
      if !SourceText.identical(patchSession, chat.sessionID) {
        patchSession = chat.sessionID
        patches.removeAll()
      }
      #if !LEGACY_SESSION_WRITER
        if chat.requiresAccountConfirmation { patches.removeAll(); return nil }
      #endif
      if !chat.running, chat.lastStatus == "completed", SourceText.identical(turn, chat.lastTurnID),
        ReplyChanges.eligible(patch: chat.turnDiff.text) {
        let text = chat.turnDiff.text
        let size = text.utf8.count + turn.utf8.count
        if size <= 8 << 20, patches.last.map({ !SourceText.identical($0.turn, turn) }) ?? true {
          var total = patches.reduce(size) { $0 + $1.turn.utf8.count + $1.text.utf8.count }
          while patches.count >= 32 || total > 8 << 20 {
            let entry = patches.removeFirst()
            total -= entry.turn.utf8.count + entry.text.utf8.count
          }
          patches.append((turn, text))
        }
        return text
      }
      return patches.last { SourceText.identical($0.turn, turn) }?.text
    }
  #endif
  #if LEGACY_REPLY_TIME
    var liveCompletionTimes = [String: Date]()
  #endif
  #if LEGACY_SUPPLEMENT
    var steering = false
  #endif
  // No entry means the normal, collapsed default. An explicit close must
  // win over expanded children without forgetting their disclosure states.
  var workDisclosure = [String: Bool]()
  var unfinishedWork = Set<String>()
  var expanded = Set<String>()
  var collapsed = Set<String>()
  var details = Set<String>()
  var readingStyle = ReadingStyle()
  var heights = [String: CGFloat]()
  var width: CGFloat = 0
}
// Animate the glyph and ink only. FeedScroll measures the final row
// height once, even when the output contains a nested scroll view.
private struct ToolChevron: View {
  let open: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  var body: some View {
    Image(systemName: "chevron.right")
      .rotationEffect(.degrees(open ? 90 : 0))
      .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: open)
  }
}
private struct ToolReveal: ViewModifier {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  func body(content: Content) -> some View {
    content.transition(reduceMotion ? .identity : .opacity.animation(.easeOut(duration: 0.16)))
  }
}
struct ActivityDetail: View {
  let memory: RowMemory
  let inspect: () -> Void
  init(row: Line, running: Bool, memory: RowMemory, inspect: @escaping () -> Void) {
    self.inspect = inspect
    self.row = row
    self.running = running
    self.memory = memory
    _open = State(initialValue: memory.details.contains(row.id))
  }
  let row: Line
  let running: Bool
  @State private var open = false
  var body: some View {
    let a = row.activity
    VStack(alignment: .leading, spacing: 5) {
      Button {
        open.toggle()
        if open {
          memory.details.insert(row.id)
          inspect()
        } else { memory.details.remove(row.id) }
      } label: {
        HStack(spacing: 7) {
          ToolChevron(open: open).font(.caption2).frame(width: 10)
          Image(systemName: row.activityIcon).frame(width: 15)
          Text(row.activityTitle).lineLimit(1).truncationMode(.middle)
          if let ms = a?.durationMs, ms >= 0 {
            Text(ms < 1000 ? "\(ms) ms" : String(format: "%.1f s", Double(ms) / 1000)).font(
              .caption
            ).monospacedDigit()
          }
          ActivityStatus(activity: a, running: running)
        }.font(.system(size: 13)).foregroundStyle(.secondary).contentShape(Rectangle())
      }.buttonStyle(.plain)
      if open {
        ScrollView([.horizontal, .vertical]) {
          Text(verbatim: row.text.isEmpty ? "暂无输出" : row.text)
            .font(.system(size: 12, design: .monospaced)).textSelection(.enabled).fixedSize()
        }.hoverScroll().frame(maxWidth: .infinity, maxHeight: 196, alignment: .leading).padding(10)
          .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 9))
          .modifier(ToolReveal())
      }
    }
  }
}

// Keep the timing dependency on this small label, separate from the
// digest, disclosure buttons, images and selectable tool output.
struct WorkDisclosure: View {
  let chat: Chat
  let turn: String
  let expanded: Bool
  let toggle: () -> Void

  var title: String {
    #if !LEGACY_CORE
      if let seconds = chat.durations[turn] {
        let minutes = seconds / 60, rest = seconds % 60
        if minutes == 0 { return "Worked for \(rest)s" }
        return rest == 0 ? "Worked for \(minutes)m" : "Worked for \(minutes)m \(rest)s"
      }
    #endif
    return "执行过程"
  }

  var body: some View {
    Button(action: toggle) {
      HStack(spacing: 7) {
        Text(verbatim: title)
        ToolChevron(open: expanded).font(.system(size: 10, weight: .medium))
      }
      .font(.system(size: ReadingPreferences.shared.style.toolSize)).foregroundStyle(.secondary)
      .frame(height: 22).contentShape(Rectangle())
    }.buttonStyle(.plain)
      .accessibilityLabel(title).accessibilityValue(expanded ? "已展开" : "已折叠")
      .help(expanded ? "收起执行过程" : "展开执行过程")
  }
}

struct TurnTime: View {
  let chat: Chat
  let turn: String

  var text: String? {
    #if LEGACY_CORE
      return nil
    #else
      guard let duration = chat.durations[turn] else { return nil }
      return duration >= 60 ? "本轮 \(duration/60) 分 \(duration%60) 秒" : "本轮 \(duration) 秒"
    #endif
  }

  var body: some View {
    if let text { Text(text).font(.caption).foregroundStyle(.tertiary).lineLimit(1) }
  }
}

struct WorkSummary: View {
  let memory: RowMemory
  let inspect: () -> Void
  init(group: RunGroup, durationTurn: String?, chat: Chat, memory: RowMemory, inspect: @escaping () -> Void) {
    self.inspect = inspect
    self.group = group
    self.durationTurn = durationTurn
    self.chat = chat
    self.memory = memory
    _expanded = State(initialValue: memory.expanded.contains(group.id))
    _showImages = State(initialValue: !memory.collapsed.contains(group.id))
  }
  let group: RunGroup
  let durationTurn: String?
  let chat: Chat
  private var project: String { chat.projectDirectory }
  @State private var expanded = false
  @State private var showImages = true
  var body: some View {
    let digest = ActivityDigest(group.rows, running: group.live)
    let gallery = !digest.images.isEmpty
    let open = gallery ? showImages : expanded
    VStack(alignment: .leading, spacing: 10) {
      Button {
        if gallery {
          showImages.toggle()
          if showImages {
            memory.collapsed.remove(group.id)
          } else {
            memory.collapsed.insert(group.id)
          }
        } else {
          expanded.toggle()
          if expanded {
            memory.expanded.insert(group.id)
            inspect()
          } else { memory.expanded.remove(group.id) }
        }
      } label: {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
          Image(systemName: digest.icon).font(.system(size: 12))
          if !digest.title.isEmpty {
            Text(digest.title).fixedSize(horizontal: false, vertical: true)
          }
          if digest.additions > 0 || digest.deletions > 0 {
            Text("+\(digest.additions)").foregroundStyle(.green).monospacedDigit()
            Text("−\(digest.deletions)").foregroundStyle(.red).monospacedDigit()
          }
          if let failure = digest.failureLabel {
            Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.red)
          }
          if digest.declined > 0 { Text("\(digest.declined) 次未执行").foregroundStyle(.orange) }
          if digest.unresolved > 0 { Text("\(digest.unresolved) 项结果未确认") }
          if digest.title.isEmpty, let live = digest.live {
            ProgressView().controlSize(.mini)
            Text(live).lineLimit(1).truncationMode(.middle)
          }
          ToolChevron(open: open).font(.system(size: 10, weight: .semibold))
          if let durationTurn { TurnTime(chat: chat, turn: durationTurn) }
        }.font(.system(size: ReadingPreferences.shared.style.toolSize)).foregroundStyle(.secondary).contentShape(Rectangle())
      }.buttonStyle(.plain)
      if !digest.title.isEmpty, let live = digest.live {
        HStack(spacing: 7) {
          ProgressView().controlSize(.mini)
          Text(live).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
            .truncationMode(.middle)
        }
      }
      if gallery && showImages {
        ScrollView(.horizontal) {
          LazyHStack(spacing: 7) {
            ForEach(digest.images, id: \.self) { source in
              ViewedImage(source: source, project: project, siblings: digest.images).id(source.key(project))
            }
          }.padding(.vertical, 1)
        }.scrollIndicators(.hidden).frame(height: 80).padding(.leading, 15)
          .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 1) }
          .modifier(ToolReveal())
      }
      if (expanded && !gallery)
        || (gallery && showImages && (digest.failures + digest.unresolved + digest.declined > 0))
      {
        VStack(alignment: .leading, spacing: 10) {
          ForEach(group.rows) { row in
            ActivityDetail(row: row, running: group.live, memory: memory, inspect: inspect)
          }
        }.padding(.leading, 15)
          .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 1) }
          .modifier(ToolReveal())
      }
    }
  }
}
#endif
