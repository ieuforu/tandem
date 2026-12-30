import Foundation
#if canImport(AppKit)
import SwiftUI
import Combine
#endif

struct Line: Identifiable, Sendable {
  enum Kind: Sendable { case user, agent, tool }
  // Keep the protocol boundary, since the command itself may contain LF.
  enum CommandOutput: Sendable {
    case none, fragment, omitted, partial, complete, completeOmitted
    var finished: Bool { self == .complete || self == .completeOmitted }
  }
  var id: String = UUID().uuidString
  let kind: Kind
  var commandOutput: CommandOutput = .none
  var commandHeaderBytes: UInt32 = 0
  var text: String
  var label: String = ""
  var photos: [Attachment] = []
  var activity: ToolActivity?
  // Async questions are ordinary assistant messages. They have no pending
  // RPC request, so their suggestions can only be copied into a draft.
  struct SuggestedAnswer: Equatable, Sendable {
    let question: String
    let answer: String

    static func == (lhs: Self, rhs: Self) -> Bool {
      SourceText.identical(lhs.question, rhs.question) && SourceText.identical(lhs.answer, rhs.answer)
    }

    static func read(_ item: JSON) -> [Self] {
      guard item.str("delivery") == "async" else { return [] }
      return item.rows("questions").flatMap { row -> [Self] in
        let title = row.str("title")
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          let options = row["options"] as? [String] else { return [] }
        return options.compactMap { option in
          guard !option.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
          return Self(question: title, answer: option)
        }
      }
    }
  }
  var suggestions: [SuggestedAnswer] = []

  func draftReply(_ choice: SuggestedAnswer, current: Line?) -> String? {
    guard let current, current.kind == .agent, SourceText.identical(id, current.id),
      current.suggestions.contains(choice) else { return nil }
    let quoted = choice.question.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
      .map { "> " + $0 }.joined(separator: "\n")
    return quoted + "\n\n" + choice.answer
  }
}
// One local send can be displayed before turn/start and acquire a server
// ID later. Keep only IDs and revisions, never the question or its photos.
struct PromptReceipt {
  let local: String
  let index: Int
  let base: Int
  var echo: (id: String, revision: Int, synthetic: Bool)?
  // The turn can finish or disconnect without a userMessage event.
  // Its local "pending" alias cannot be sought in server history.
  var surrogate: String? { echo?.synthetic == true ? echo?.id : nil }

  mutating func confirm(_ pending: String, as id: String, revision: Int, synthetic: Bool = false) {
    guard !pending.isEmpty, SourceText.identical(pending, local), echo == nil else { return }
    echo = (id, revision, synthetic)
  }
}

// A server question is scoped to a single pending request. Its in-progress
// answers never join the chat draft, undo stack or saved workspace.
@MainActor final class QuestionForm: ObservableObject {
  struct Question: Identifiable {
    struct Option: Identifiable {
      let id: String
      let detail: String
    }
    let id: String
    let header: String
    let text: String
    let options: [Option]
    let acceptsText: Bool
    let secret: Bool
  }
  enum Answer: Equatable {
    case option(String)
    case text(String)
  }
  let questions: [Question]
  let blocking: Bool
  // A field editor may commit once more after its card leaves the queue.
  // nil discards the answers and makes that transition irreversible.
  @Published private var storage: [String: Answer]? = [:]
  var active: Bool { storage != nil }
  var answers: [String: Answer] {
    get { storage ?? [:] }
    set { if active { storage = newValue } }
  }
  func invalidate() { storage = nil }

  init?(_ params: JSON) {
    let rows = params.rows("questions")
    guard !rows.isEmpty else { return nil }
    var ids = Set<String>(), questions = [Question]()
    for row in rows {
      let id = row.str("id"), text = row.str("question")
      guard !id.isEmpty, ids.insert(id).inserted,
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
      var options = [Question.Option](), labels = Set<String>()
      if let value = row["options"], !(value is NSNull) {
        guard let offered = value as? [JSON] else { return nil }
        for item in offered {
          let label = item.str("label")
          guard !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            labels.insert(label).inserted else { return nil }
          options.append(.init(id: label, detail: item.str("description")))
        }
      }
      questions.append(Question(id: id, header: row.str("header"), text: text, options: options,
        acceptsText: options.isEmpty || row["isOther"] as? Bool == true,
        secret: row["isSecret"] as? Bool == true))
    }
    self.questions = questions
    blocking = params["isBlocking"] as? Bool ?? true
  }

  func answer(for question: Question) -> String? {
    switch storage?[question.id] {
    case .option(let label):
      return question.options.first(where: { $0.id == label })?.id
    case .text(let text):
      guard question.acceptsText, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { return nil }
      return text
    case nil: return nil
    }
  }

  var unanswered: [Question] {
    active ? questions.filter { answer(for: $0) == nil } : []
  }

  var result: JSON? {
    var values = JSON()
    for question in questions {
      guard let value = answer(for: question) else { return nil }
      values[question.id] = ["answers": [value]]
    }
    return ["answers": values]
  }
}

struct Consent: Identifiable {
  var id = UUID()
  var key: Any
  var title: String
  var detail: String
  var yes: JSON?
  var no: JSON
  var form: QuestionForm? = nil
  // JSON-RPC distinguishes numeric request IDs from string IDs.
  func matches(_ other: Any) -> Bool {
    switch (key, other) {
    case let (a as String, b as String): SourceText.identical(a, b)
    default:
      if let number = WireJSON.integerID(key) { number == WireJSON.integerID(other) }
      else { false }
    }
  }
}
struct Choice: Identifiable {
  let id: String
  let name: String
  var levels: [String] = []
  var acceptsImages = true
  var supportsFast = false
}
enum CodexMode: String, CaseIterable, Identifiable {
  case readOnly, workspace, fullAccess
  var id: Self { self }
  var label: String {
    switch self {
    case .readOnly: "只读"
    case .workspace: "自动"
    case .fullAccess: "完全访问"
    }
  }
  var sandbox: String {
    switch self {
    case .readOnly: "read-only"
    case .workspace: "workspace-write"
    case .fullAccess: "danger-full-access"
    }
  }
  // Full access never waits for approval. Rules requiring confirmation still block execution.
  private var approval: String { self == .fullAccess ? "never" : "on-request" }
  func threadParameters(_ cwd: String) -> JSON {
    ["sandbox": sandbox, "approvalPolicy": approval, "cwd": cwd]
  }
  func turnParameters(_ cwd: String) -> JSON {
    let policy: JSON
    switch self {
    case .readOnly: policy = ["type": "readOnly"]
    case .workspace:
      policy = [
        "type": "workspaceWrite", "writableRoots": [cwd], "networkAccess": false,
        "excludeTmpdirEnvVar": true, "excludeSlashTmp": true,
      ]
    case .fullAccess: policy = ["type": "dangerFullAccess"]
    }
    return ["sandboxPolicy": policy, "approvalPolicy": approval]
  }
}

// Bind saved permissions to the resolved folder, including its identity
// on disk. Both ordinary sends and delayed sends consult the same policy.
@MainActor enum ProjectMode {
  static func key(_ path: String) -> String? {
    guard path.hasPrefix("/"), !path.utf8.contains(0), let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    // Foundation turns /private/tmp back into the /tmp symlink. Look up
    // the target first, then keep the existing spelling of preference keys.
    guard let target = String(validatingCString: resolved),
      let attrs = try? FileManager.default.attributesOfItem(atPath: target),
      attrs[.type] as? FileAttributeType == .typeDirectory,
      let device = attrs[.systemNumber] as? NSNumber,
      let inode = attrs[.systemFileNumber] as? NSNumber
    else { return nil }
    let dir = URL(fileURLWithPath: target, isDirectory: true).standardizedFileURL
    return "Tandem.codex.mode.v1.\(device).\(inode)." + Data(dir.path.utf8).base64EncodedString()
  }
  static func saved(_ key: String, session: String, defaults: UserDefaults = .standard) -> CodexMode {
    if !session.isEmpty, let value = defaults.string(forKey: key + "." + session) {
      return CodexMode(rawValue: value) ?? .readOnly
    }
    if let value = defaults.object(forKey: key) as? String {
      return CodexMode(rawValue: value) ?? .readOnly
    }
    return defaults.bool(forKey: key) ? .workspace : .readOnly
  }
}

struct HistoryPage: Sendable {
  var lines = [Line]()
  var durations = [String: Int]()
  var turnIDs = [String]()
  var results = [String: TurnResult]()
  var status: String
  var next = ""
  init(_ turns: [JSON]) {
    status = turns.last?.str("status") ?? ""
    for turn in turns {
      let key = turn.str("id")
      guard !key.isEmpty, results[key] == nil else { continue }
      turnIDs.append(key)
      let result = TurnResult.codex(turn)
      results[key] = result
      if let ms = turn["durationMs"] as? Int, ms >= 0 { durations[key] = max(1, ms / 1000) }
      let terminal = result.terminal
      lines += turn.rows("items").compactMap { Chat.line($0, turn: key, completed: terminal) }
    }
  }
  @MainActor static func read(_ rpc: RPC, id: String, before: String = "") async throws -> Self {
    var args: JSON = [
      "threadId": id, "limit": before.isEmpty ? 8 : 16, "sortDirection": "desc",
      "itemsView": "full",
    ]
    if !before.isEmpty { args["cursor"] = before }
    let result = try await rpc.call("thread/turns/list", args)
    guard let page = result["page"] as? Self else { throw Issue("未能读取历史分页。") }
    if !before.isEmpty && page.next == before { throw Issue("历史分页未前进，请重试。") }
    return page
  }
}
// Observe this counter at the timeline boundary. An append to an existing
// reply does not change the composer, sidebar, toolbar or inspector.
@MainActor final class TranscriptRevision: ObservableObject {
  // Model consumers (including pending history reads) always see the latest
  // revision. Hidden pages can skip publications and catch up in one step.
  private(set) var current = 0
  @Published private(set) var value = 0
  func advance(publish: Bool = true) {
    current &+= 1
    if publish { value = current }
  }
  func reveal() {
    if value != current { value = current }
  }
}

// Codex replaces the whole patch. Only the inspector observes live updates.
// Completed replies can look up a bounded, tab-local copy by exact turn ID.
@MainActor final class TurnDiff: ObservableObject {
  @Published private(set) var text = ""
  static let byteLimit = 8 << 20
  static let turnLimit = 32
  private enum Phase { case waiting, live, completed }
  private var phase = Phase.waiting
  private var owner = ""
  private var history = [(turn: String, patch: String)]()
  private var bytes = 0

  // An explicit empty update supersedes any earlier patch. Missing data is nil.
  func completedPatch(for turn: String) -> String? {
    if SourceText.identical(turn, owner) { return phase == .completed ? text : nil }
    return history.last { SourceText.identical($0.turn, turn) }?.patch
  }

  private func evict(_ index: Int) {
    let entry = history.remove(at: index)
    bytes -= entry.turn.utf8.count + entry.patch.utf8.count
  }

  func reset() {
    history.removeAll()
    bytes = 0
    begin()
  }

  func begin(_ turn: String = "") {
    owner = turn
    phase = .waiting
    if !turn.isEmpty, let prior = history.firstIndex(where: { SourceText.identical($0.turn, turn) }) {
      evict(prior)
    }
    if !text.isEmpty { text = "" }
  }

  func replace(_ value: String, for turn: String) {
    guard !turn.isEmpty, SourceText.identical(owner, turn) else { return }
    phase = .live
    guard !SourceText.identical(text, value) else { return }
    text = value
  }

  func complete(_ turn: String) {
    guard phase == .live, SourceText.identical(owner, turn) else { return }
    phase = .completed
    // Oversized patches remain readable only while they are the current patch.
    let size = turn.utf8.count + text.utf8.count
    guard size <= Self.byteLimit else { return }
    while history.count >= Self.turnLimit || bytes + size > Self.byteLimit { evict(0) }
    history.append((turn, text))
    bytes += size
  }
}

enum InspectorTab: String, CaseIterable, Sendable {
  case activity = "动态"
  case files = "文件"
  case diff = "差异"

  var key: String {
    switch self {
    case .activity: "1"
    case .files: "2"
    case .diff: "3"
    }
  }
}

// Old pages are independently addressable by the cursor that originally read
// them. Keep the newest snapshot and all subsequent local activity outside the
// sliding window. No history text, attachments or credentials go to disk.
struct HistoryWindow {
  struct Ticket {
    let cursor: String
    let turns: [String]
    let first: String
    let last: String
    let count: Int
    let bytes: Int
    let rowFingerprint: Int
    init?(_ page: HistoryPage, cursor: String) {
      guard !cursor.isEmpty, let head = page.lines.first, head.kind == .user,
        let end = page.lines.last, !page.turnIDs.isEmpty,
        page.turnIDs.allSatisfy({ page.results[$0]?.terminal == true }) else { return nil }
      self.cursor = cursor
      turns = page.turnIDs
      first = head.id
      last = end.id
      count = page.lines.count
      var fingerprint = Hasher()
      for line in page.lines { fingerprint.combine(line.id.utf8.count); fingerprint.combine(line.id) }
      rowFingerprint = fingerprint.finalize()
      bytes = page.lines.reduce(0) { n, line in
        n + MemoryLayout<Line>.stride + line.text.utf8.count + line.label.utf8.count
          + line.photos.reduce(0) { $0 + $1.data.count }
      }
    }
  }

  // Reading order: visible history (oldest first), skipped pages (oldest
  // last), pinned recent turns. Only evict at a full turn boundary.
  private var resident: [Ticket] = []
  private var skipped: [Ticket] = []
  private var boundary = ""
  private var cost = 0
  private(set) var count = 0
  var gap: String? { skipped.isEmpty ? nil : boundary }
  var pending: Ticket? { skipped.last }
  var recentCursor: String? { skipped.first?.cursor }
  var gapPages: Int { skipped.count }
  // Even an oversized incoming page retains one adjacent page. The feed
  // verifies that the reader is still on it when the RPC completes.
  var secondPage: String? { resident.dropFirst().first?.first }
  var lastPage: String? { resident.last?.first }
  var overBudget: Bool {
    resident.count > 2 && (resident.count > 10 || cost > 12 << 20 || count > 2_048)
  }

  mutating func track(_ page: HistoryPage, cursor: String, following: Line?) {
    guard let following, following.kind == .user,
      let ticket = Ticket(page, cursor: cursor) else { return }
    if let first = resident.first, first.first != following.id {
      guard skipped.isEmpty else { return }
      self = HistoryWindow()
    }
    if resident.isEmpty { boundary = following.id }
    resident.insert(ticket, at: 0)
    cost += ticket.bytes
    count += ticket.count
  }

  // A partial or overlapping page above the window may be readable but
  // cannot be evicted. Keep the gap addressable even with that extra prefix.
  func fits(_ lines: [Line], start: Int = 0) -> Bool {
    guard !resident.isEmpty, start >= 0, start + count < lines.count,
      lines[start + count].id == boundary else { return false }
    var i = start
    for ticket in resident {
      guard lines[i].id == ticket.first, lines[i + ticket.count - 1].id == ticket.last else { return false }
      i += ticket.count
    }
    return true
  }

  // Return the exact contiguous range to release. Moving towards the present
  // puts discarded older pages back behind the ordinary earlier-page cursor.
  mutating func trim(older: Bool, cursor: inout String) -> Range<Int> {
    let total = count
    while overBudget {
      let ticket = older ? resident.removeLast() : resident.removeFirst()
      count -= ticket.count
      cost -= ticket.bytes
      if older { skipped.append(ticket) }
      else { cursor = ticket.cursor }
    }
    return older ? count..<total : 0..<(total - count)
  }

  mutating func restore(_ page: HistoryPage, cursor: String, in lines: [Line], start: Int) -> Bool {
    guard let old = pending, cursor == old.cursor, fits(lines, start: start),
      let ticket = Ticket(page, cursor: cursor), ticket.turns == old.turns,
      ticket.first == old.first, ticket.last == old.last,
      ticket.count == old.count, ticket.rowFingerprint == old.rowFingerprint else { return false }
    var ids = Set(lines.map(\.id))
    guard page.lines.allSatisfy({ ids.insert($0.id).inserted }) else { return false }
    skipped.removeLast()
    resident.append(ticket)
    count += ticket.count
    cost += ticket.bytes
    return true
  }
}
