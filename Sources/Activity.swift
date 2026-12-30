import Foundation

#if LIVE && LEGACY_ACTIVITY
  @testable import TandemCore
  // The old running process lacks structured item data. Never infer file
  // operations or image paths from shell scripts or their stdout.
  extension Line {
    var activity: ToolActivity? {
      guard kind == .tool else { return nil }
      let fields = label.components(separatedBy: " · ")
      let state = ToolActivity.State(fields.count > 1 ? fields.last ?? "" : "")
      switch fields.first {
      case "终端": return ToolActivity(kind: .shell, state: state, actions: [.command])
      case "文件变更": return ToolActivity(kind: .edit, state: state)
      case "imageView": return ToolActivity(kind: .image, state: .unspecified)
      case "webSearch": return ToolActivity(kind: .web, state: .unspecified)
      default: return nil
      }
    }
  }
#endif

// turn/plan/updated replaces a live checklist. It has no transcript item
// ID and is independent of the assistant's streamed plan text.
struct TurnPlan: Sendable, Equatable {
  enum Status: String, Sendable {
    case pending, inProgress, completed
    var title: String {
      switch self {
      case .pending: "待办"
      case .inProgress: "进行中"
      case .completed: "已完成"
      }
    }
  }
  struct Step: Sendable {
    let text: String
    let status: Status
  }
  let turn: String
  let explanation: String
  let steps: [Step]
  let completed: Int

  init?(_ params: JSON) {
    guard let rows = params["plan"] as? [JSON] else { return nil }
    var steps = [Step](), done = 0
    for row in rows {
      let text = row.str("step")
      guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        let status = Status(rawValue: row.str("status")) else { return nil }
      steps.append(Step(text: text, status: status))
      if status == .completed { done += 1 }
    }
    turn = params.str("turnId")
    explanation = params.str("explanation")
    self.steps = steps
    completed = done
  }

  static func == (a: Self, b: Self) -> Bool {
    a.turn == b.turn && a.explanation.utf8.elementsEqual(b.explanation.utf8)
      && a.steps.elementsEqual(b.steps) { $0.status == $1.status && $0.text.utf8.elementsEqual($1.text.utf8) }
  }

  var copyText: String {
    let items = steps.enumerated().map { i, step in
      "\(i + 1). [\(step.status.title)] \(step.text)"
    }
    return (explanation.isEmpty ? "" : explanation + "\n\n") + items.joined(separator: "\n")
  }
}

// One record per server item. The display groups these records but never
// creates extra transcript items or replaces the original command/output.
struct ToolActivity: Sendable, Equatable {
  enum Kind: Sendable { case shell, image, edit, web, plan, collaboration, review, other }
  enum External: String, Sendable, Equatable {
    case mcp = "mcpToolCall", dynamic = "dynamicToolCall"

    func title(_ item: JSON) -> String {
      [item.str(self == .mcp ? "server" : "namespace"), item.str("tool")]
        .filter { !$0.isEmpty }.joined(separator: " · ")
    }
  }
  enum Action: Sendable, Equatable {
    case read(String)
    case search(String)
    case list(String)
    case command
  }
  enum WebAction: Sendable, Equatable {
    case search(Int), openPage, findInPage, other

    var label: String {
      switch self {
      case .search: "网页搜索"
      case .openPage: "打开网页"
      case .findInPage: "页内查找"
      case .other: "浏览网页"
      }
    }

    static func read(_ item: JSON) -> (Self, String) {
      let action = item.obj("action"), fallback = item.str("query")
      switch action.str("type") {
      case "search":
        let query = action.str("query")
        // Codex can abbreviate the top-level query to "first ...". Keep
        // the original order and count the batch once, even with a summary.
        var terms = (action["queries"] as? [String] ?? []).filter { !$0.isEmpty }
        guard !terms.isEmpty else { return (.search(1), query.isEmpty ? fallback : query) }
        let count = terms.count
        if !query.isEmpty && !terms.contains(where: { $0.utf8.elementsEqual(query.utf8) }) {
          terms.insert(query, at: 0)
        }
        return (.search(count), terms.joined(separator: "\n"))
      case "openPage":
        let url = action.str("url")
        return (.openPage, url.isEmpty ? fallback : url)
      case "findInPage":
        let details = [action.str("pattern"), action.str("url")].filter { !$0.isEmpty }
        return (.findInPage, details.isEmpty ? fallback : details.joined(separator: "\n"))
      case "" where !fallback.isEmpty: return (.search(1), fallback)
      default: return (.other, fallback)
      }
    }
  }
  enum State: Sendable {
    case active, done, failed, declined, unspecified
    init(_ raw: String) {
      switch raw {
      case "inProgress", "in_progress", "running", "pending": self = .active
      case "completed", "success", "succeeded": self = .done
      case "failed", "error": self = .failed
      case "declined", "cancelled", "canceled", "denied": self = .declined
      default: self = .unspecified
      }
    }
  }
  var kind: Kind
  var state: State
  var external: External?
  var webAction: WebAction?
  var actions: [Action] = []
  var paths: [String] = []
  var additions = 0
  var deletions = 0
  // Chat.line joins each path, LF and body with another LF between files.
  // Keep the original boundaries. Searching that text for the next path
  // would split a newly added file containing that path on its own line.
  struct FileEdit: Equatable, Sendable {
    let path: String
    let kind: String
    let body: Range<Int>  // UTF-8 offsets into Line.text
    let additions: Int
    let deletions: Int
    var destination: String?
  }
  var fileEdits = [FileEdit]()
  // A receiver ID can be known before any state arrives. The message and
  // prompt remain in the original tool output, outside these typed fields.
  struct AgentSnapshot: Equatable, Sendable {
    let id: String
    let path: String
    let status: String
    var restarted = false
    var durationMs: Int?
  }
  var agentSnapshots = [AgentSnapshot]()
  var title = ""
  var exitCode: Int?
  var durationMs: Int?

  // The call's status describes the RPC, not the agents it observed.
  // A successful wait can report an error from one child while others run.
  static func collaboration(_ item: JSON, started: Bool) -> (Self, String) {
    let model = [item.str("model"), item.str("reasoningEffort")].filter { !$0.isEmpty }
      .joined(separator: " · ")
    if item.str("type") == "subAgentActivity" {
      let path = item.str("agentPath"), id = item.str("agentThreadId")
      let name = path.split(separator: "/").last.map(String.init) ?? id
      let kind = item.str("kind")
      let event = switch kind {
      case "started": "已启动"
      case "interacted": "有新互动"
      case "interrupted": "已中断"
      case "completed": "已完成"
      default: kind.isEmpty ? "状态未知" : kind
      }
      let title = ["子代理", String(name.prefix(48)), event].filter { !$0.isEmpty }.joined(separator: " ")
      let body = [title, path, id, model].filter { !$0.isEmpty }.joined(separator: "\n")
      // Lifecycle notices are snapshots, not outstanding calls or successful tasks.
      var activity = Self(kind: .collaboration, state: .unspecified, title: title)
      if !id.isEmpty {
        activity.agentSnapshots = [AgentSnapshot(id: id, path: path, status: kind)]
      }
      return (activity, body)
    }

    let states = item.obj("agentsStates")
    var seen = Set<String>()
    var targets = (item["receiverThreadIds"] as? [String] ?? []).filter {
      !$0.isEmpty && seen.insert($0).inserted
    }
    // listAgents may supply just the map. Use a stable order for history replays.
    targets += states.keys.filter { !$0.isEmpty && !seen.contains($0) }.sorted()
    let agents = targets.count > 1 ? " \(targets.count) 个子代理" : "子代理"
    let tool = item.str("tool")
    var title = switch tool {
    case "spawnAgent": "启动" + agents
    case "sendInput": "向" + agents + "补充输入"
    case "sendMessage": "向" + agents + "发送消息"
    case "followupTask": "向" + agents + "追加任务"
    case "resumeAgent": "恢复" + agents
    case "interruptAgent": "中断" + agents
    case "closeAgent": "关闭" + agents
    case "wait": "等待" + agents
    case "listAgents": "查看子代理列表"
    default: tool.isEmpty ? "子代理协作" : "子代理协作 · " + tool
    }
    var details = [model, item.str("prompt")]
    let callStatus = item.str("status")
    var state = State(callStatus)
    if callStatus.isEmpty && started { state = .active }
    if item["success"] as? Bool == false || item["error"] is JSON { state = .failed }
    let restarted = state == .done
      && ["resumeAgent", "resume_agent", "followupTask", "followup_task"].contains(tool)
    var snapshots = [AgentSnapshot]()
    var errors = 0
    for id in targets {
      let agent = states.obj(id)
      let raw = agent.str("status")
      if state == .active || state == .done || !raw.isEmpty {
        var snapshot = AgentSnapshot(id: id, path: agent.str("agentPath"), status: raw,
          restarted: restarted && seen.contains(id))
        // Only a duration attached to this child is a child duration.
        #if !LEGACY_ACTIVITY
          if let ms = WireJSON.integerID(agent["durationMs"]), ms >= 0 { snapshot.durationMs = ms }
        #endif
        snapshots.append(snapshot)
      }
      let status = switch raw {
      case "pendingInit": "启动中"
      case "running": "运行中"
      case "completed": "已完成"
      case "interrupted": "已中断"
      case "errored": "失败"
      case "shutdown": "已关闭"
      case "notFound": "未找到"
      default: raw
      }
      if raw == "errored" || raw == "notFound" { errors += 1 }
      details.append(status.isEmpty ? id : id + " · " + status)
      details.append(agent.str("message"))
    }
    if errors > 0 { title += " · \(errors) 个异常" }
    if callStatus == "interrupted" { title += " · 已中断" }
    details.insert([tool, callStatus].filter { !$0.isEmpty }.joined(separator: " · "), at: 0)
    details += [item.str("output"), item.obj("error").str("message")]
    return (Self(kind: .collaboration, state: state, agentSnapshots: snapshots, title: title),
      details.filter { !$0.isEmpty }.joined(separator: "\n"))
  }

  static func externalText(_ item: JSON) -> String {
    guard let source = External(rawValue: item.str("type")) else { return "" }
    let header = [source.title(item), item.str("status")].filter { !$0.isEmpty }.joined(separator: " · ")
    var lines = [header, item.obj("error").str("message")].filter { !$0.isEmpty }
    // MCP tool errors can have a failed status and ordinary result text
    // with no error object. Only project displayable text from either API.
    let content = source == .mcp ? item.obj("result")["content"] : item["contentItems"]
    let type = source == .mcp ? "text" : "inputText"
    for case let block as JSON in content as? [Any] ?? [] {
      guard block.str("type") == type, let text = block["text"] as? String else { continue }
      if let value = block["annotations"] {
        guard let annotations = value as? JSON else { continue }
        if let audience = annotations["audience"] {
          guard let roles = audience as? [String], roles.contains("user"),
            roles.allSatisfy({ $0 == "user" || $0 == "assistant" }) else { continue }
        }
      }
      lines.append(text)
    }
    return lines.joined(separator: "\n")
  }

  static func codex(_ item: JSON, started: Bool) -> Self {
    var status = State(item.str("status"))
    if status == .unspecified && item.str("status").isEmpty {
      status = started ? .active : .done
    }
    let type = item.str("type")
    var record = Self(kind: .other, state: status, title: type)
    record.durationMs = item["durationMs"] as? Int
    if let source = External(rawValue: type) {
      record.external = source
      record.title = source.title(item)
      if item["success"] as? Bool == false || item["error"] is JSON { record.state = .failed }
      return record
    }
    switch type {
    case "commandExecution":
      record.kind = .shell
      record.exitCode = item["exitCode"] as? Int
      if status == .done, let exit = record.exitCode, exit != 0 { record.state = .failed }
      for action in item.rows("commandActions") {
        let path = action.str("path")
        switch action.str("type") {
        case "read": record.actions.append(.read(path.isEmpty ? action.str("name") : path))
        case "search": record.actions.append(.search(action.str("query")))
        case "listFiles": record.actions.append(.list(path))
        default: record.actions.append(.command)
        }
      }
      if record.actions.isEmpty { record.actions = [.command] }
    case "fileChange":
      record.kind = .edit
      var offset = 0
      for change in item.rows("changes") {
        let path = change.str("path")
        if !path.isEmpty { record.paths.append(path) }
        guard record.state == .done else { continue }
        let diff = change.str("diff"), kind = change.obj("kind").str("type")
        let start = offset + path.utf8.count + 1, end = start + diff.utf8.count
        offset = end + 1
        let added = record.additions, removed = record.deletions
        record.countDiff(diff, kind: kind)
        // A missing body supplies no evidence of an edit. An explicitly
        // empty file, on the other hand, can be created or removed.
        guard !path.isEmpty, change["diff"] is String,
          kind == "add" || kind == "delete" || diff.utf8.contains(where: { $0 > 32 })
        else { continue }
        let action = change.obj("kind")
        let move = action.str("move_path").isEmpty ? action.str("movePath") : action.str("move_path")
        record.fileEdits.append(FileEdit(path: path, kind: kind, body: start..<end,
          additions: record.additions - added, deletions: record.deletions - removed,
          destination: kind == "update" && !move.isEmpty ? move : nil))
      }
    case "imageView":
      record.kind = .image
      if !item.str("path").isEmpty { record.paths = [item.str("path")] }
    case "webSearch":
      record.kind = .web
      (record.webAction, record.title) = WebAction.read(item)
    case "enteredReviewMode", "exitedReviewMode":
      // Both are mode changes. Leaving review mode reports no verdict.
      record.kind = .review
      record.state = .unspecified
      record.title = type == "enteredReviewMode" ? "开始代码审查" : "结束代码审查"
    case "plan": record.kind = .plan
    case "functionCallOutput": record.title = item.str("name")
    case "contextCompaction": record.title = "压缩上下文"
    case "imageGeneration": record.title = "生成图片"
    default: break
    }
    return record
  }

  private mutating func countDiff(_ diff: String, kind: String) {
    guard !diff.isEmpty else { return }
    let bytes = diff.utf8
    if kind == "add" || kind == "delete" {
      // Codex supplies the entire file, even when it contains a patch.
      // Match Rust str::lines(): each LF and a final unterminated line.
      var count = bytes.last == 10 ? 0 : 1
      for byte in bytes where byte == 10 { count += 1 }
      if kind == "add" { additions += count } else { deletions += count }
      return
    }
    // Unified diff signs are bytes. A combining mark at the start of
    // changed text can form one Swift Character with the preceding sign.
    var inHunk = false
    for line in bytes.split(separator: 10) {
      if !inHunk {
        if line.starts(with: "@@ ".utf8) { inHunk = true; continue }
        // Keep supporting headerless snippets from untyped older records.
        if kind == "update" || line.starts(with: "+++ ".utf8) || line.starts(with: "--- ".utf8) { continue }
      }
      if line.first == UInt8(ascii: "+") { additions += 1 }
      if line.first == UInt8(ascii: "-") { deletions += 1 }
    }
  }

  mutating func updateACP(_ event: JSON) {
    if !event.str("title").isEmpty { title = event.str("title") }
    if !event.str("status").isEmpty { state = State(event.str("status")) }
    let locations = event.rows("locations").map { $0.str("path") }.filter { !$0.isEmpty }
    if !locations.isEmpty { paths = locations }
    switch event.str("kind") {
    case "read", "search", "execute": kind = .shell
    case "edit", "delete", "move": kind = .edit
    default: break
    }
    switch event.str("kind") {
    case "read": actions = paths.isEmpty ? [.read("")] : paths.map(Action.read)
    case "search": actions = [.search("")]
    case "execute": actions = [.command]
    default:
      if case .read? = actions.first, !locations.isEmpty { actions = paths.map(Action.read) }
    }
  }
}
