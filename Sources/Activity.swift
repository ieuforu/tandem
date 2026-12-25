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

// One record per server item. The display groups these records but never
// creates extra transcript items or replaces the original command/output.
struct ToolActivity: Sendable, Equatable {
  enum Kind: Sendable { case shell, image, edit, web, plan, other }
  enum Action: Sendable, Equatable {
    case read(String)
    case search(String)
    case list(String)
    case command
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
  var actions: [Action] = []
  var paths: [String] = []
  var additions = 0
  var deletions = 0
  var title = ""
  var exitCode: Int?
  var durationMs: Int?

  static func codex(_ item: JSON, started: Bool) -> Self {
    var status = State(item.str("status"))
    if status == .unspecified && item.str("status").isEmpty {
      status = started ? .active : .done
    }
    let type = item.str("type")
    var record = Self(kind: .other, state: status, title: type)
    record.durationMs = item["durationMs"] as? Int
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
      for change in item.rows("changes") {
        let path = change.str("path")
        if !path.isEmpty { record.paths.append(path) }
        if record.state == .done {
          record.countDiff(change.str("diff"), kind: change.obj("kind").str("type"))
        }
      }
    case "imageView":
      record.kind = .image
      if !item.str("path").isEmpty { record.paths = [item.str("path")] }
    case "webSearch":
      record.kind = .web
      record.title = item.str("query")
    case "plan": record.kind = .plan
    case "mcpToolCall", "dynamicToolCall", "collabAgentToolCall":
      record.title = [item.str("server"), item.str("tool")].filter { !$0.isEmpty }.joined(
        separator: " · ")
      if item["success"] as? Bool == false || item["error"] is JSON { record.state = .failed }
    case "functionCallOutput": record.title = item.str("name")
    case "contextCompaction": record.title = "压缩上下文"
    case "imageGeneration": record.title = "生成图片"
    default: break
    }
    return record
  }

  private mutating func countDiff(_ diff: String, kind: String) {
    // Add/delete can carry plain file contents. Updates use unified hunks.
    guard !diff.isEmpty else { return }
    let hasHunks = diff.hasPrefix("@@") || diff.contains("\n@@")
    var inHunk = !hasHunks
    let lines = diff.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    for line in lines.dropLast(diff.last?.isNewline == true ? 1 : 0) {
      if !hasHunks && (kind == "add" || kind == "delete") {
        if kind == "add" { additions += 1 } else { deletions += 1 }
      } else if line.hasPrefix("@@") {
        inHunk = true
      } else if inHunk {
        if line.hasPrefix("+") && (hasHunks || !line.hasPrefix("+++ ")) { additions += 1 }
        if line.hasPrefix("-") && (hasHunks || !line.hasPrefix("--- ")) { deletions += 1 }
      }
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
