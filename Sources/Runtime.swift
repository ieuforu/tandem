import Foundation

// Transport state is independent of the outcome of a prompt.
enum AgentLink: Equatable {
  case normal, refreshing, stale
  case reconnecting(Int)
  case offline, occupied
  var label: String? {
    switch self {
    case .normal: nil
    case .refreshing: "同步中"
    case .stale: "同步未完成"
    case .reconnecting(let attempt): "重连中 · \(attempt)/3"
    case .offline: "连接中断"
    case .occupied: "会话占用中"
    }
  }
}

struct TurnResult: Sendable, Equatable {
  let status: String
  var message = ""
  var terminal: Bool { ["completed", "failed", "interrupted"].contains(status) }
  var label: String {
    switch status {
    case "completed": "已完成"
    case "interrupted": "已停止"
    case "failed": "执行失败"
    default: "结果待确认"
    }
  }

  static func codex(_ turn: JSON) -> Self {
    let status = turn.str("status")
    guard status == "failed" else { return Self(status: status) }
    let error = turn.obj("error")
    let code = error.str("codexErrorInfo")
    let hint: String
    switch code {
    case "usageLimitExceeded", "sessionBudgetExceeded", "apiKeySpendLimitExceeded",
      "projectSpendLimitExceeded", "organizationSpendLimitExceeded", "gatewaySpendLimitExceeded":
      hint = "额度已用完，请检查当前账号的用量。"
    case "unauthorized": hint = "登录已失效，请检查 Codex 登录状态。"
    case "rateLimitExceeded", "serverOverloaded": hint = "服务繁忙，请稍后再试。"
    case "contextWindowExceeded": hint = "上下文已满，请精简内容或新建会话。"
    default: hint = ""
    }
    let description = [hint, error.str("message")].filter { !$0.isEmpty }.joined(separator: " ")
    return Self(status: status, message: description.isEmpty ? "本轮执行失败" : description)
  }

  static func acp(_ reason: String) -> Self {
    switch reason {
    case "end_turn": Self(status: "completed")
    case "cancelled": Self(status: "interrupted")
    case "": Self(status: "unknown", message: "未收到本轮结束原因。")
    default: Self(status: "failed", message: reason)
    }
  }
}

enum AgentEvent {
  case item(Line, final: Bool)
  case delta(id: String, kind: Line.Kind, text: String)
  case finished(TurnResult)
  case disconnected(String)
}

extension Line {
  var turnID: String { String(id.prefix { $0 != "/" }) }
  func sameContent(as other: Line) -> Bool {
    id == other.id && kind == other.kind && label == other.label && text == other.text
      && activity == other.activity
      && photos.elementsEqual(other.photos) { $0.data == $1.data }
  }
}

extension HistoryPage {
  // Persisted items can be renumbered by Codex after the live process exits.
  // Join by turn first. Inside an unfinished turn protect streamed content.
  func reconciled(with old: [Line]) -> [Line] {
    var grouped = Dictionary(grouping: old, by: \.turnID)
    var seen = Set<String>()
    let incoming = Dictionary(grouping: lines.filter { seen.insert($0.id).inserted }, by: \.turnID)
    var merged = [Line]()
    for id in turnIDs {
      guard var fresh = incoming[id] else {
        merged += grouped.removeValue(forKey: id) ?? []
        continue
      }
      guard let previous = grouped.removeValue(forKey: id) else {
        merged += fresh
        continue
      }
      let byID = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
      for i in fresh.indices {
        guard let live = byID[fresh[i].id] else { continue }
        if live.sameContent(as: fresh[i]) {
          fresh[i] = live
        } else {
          if fresh[i].photos.isEmpty { fresh[i].photos = live.photos }
          if fresh[i].text.isEmpty
            || (results[id]?.terminal != true && live.text.hasPrefix(fresh[i].text))
          {
            fresh[i].text = live.text
          }
        }
      }
      merged += fresh
      if results[id]?.terminal != true {
        merged += previous.filter { !seen.contains($0.id) }
      }
    }
    // The read is the tail. Preserve everything previously paged in before it.
    return old.filter { grouped[$0.turnID] != nil } + merged
  }

  mutating func prepend(_ page: Self) {
    let existing = Set(turnIDs)
    turnIDs.insert(contentsOf: page.turnIDs.filter { !existing.contains($0) }, at: 0)
    lines.insert(contentsOf: page.lines.filter { !existing.contains($0.turnID) }, at: 0)
    durations.merge(page.durations) { current, _ in current }
    results.merge(page.results) { current, _ in current }
    next = page.next
  }
}
