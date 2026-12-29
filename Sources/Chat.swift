import Foundation
#if canImport(AppKit)
import SwiftUI
import Combine
import QuartzCore
#endif

// Only the display link consumes this policy. AppKit keeps control of
// scrolling; a requested cadence is not a measurement of presented frames.
enum StreamRate {
  static func target(screen: Int, preference: Int, lowPower: Bool, hot: Bool) -> Int {
    let available = screen > 0 ? min(screen, 120) : 60
    if lowPower || hot { return min(30, available) }
    return min(available, preference == 30 || preference == 60 ? preference : 120)
  }
}

// One clock per chat. The visible transcript provides the clock source, not
// ownership of the text. NSView's link follows the window between displays.
@MainActor private final class DeltaClock {
  private var fallback: Task<Void, Never>?
  private var delivery: ((Bool) -> Void)?
  weak private(set) var view: NSView?
  #if canImport(AppKit)
  // The run loop retains a display link even while paused. Never let its
  // target hold the owner, and invalidate on detach as well as destruction.
  private final class Tick: NSObject {
    weak var clock: DeltaClock?
    @MainActor @objc func fire(_ sender: CADisplayLink) {
      guard let clock, sender === clock.link, !sender.isPaused else { return }
      clock.deliver(onDisplay: true)
    }
  }

  private var link: CADisplayLink?
  private weak var lastScreen: NSScreen?
  private var nextPolicyCheck: CFTimeInterval = 0
  private var requestedRate = 0

  isolated deinit { link?.invalidate() }

  func bind(_ next: NSView?) {
    guard next !== view || (next == nil && link != nil) else { return }
    link?.invalidate()
    link = nil
    requestedRate = 0
    view = next
    // An already scheduled fallback still commits the pending batch if
    // the transcript goes away. Never publish during a SwiftUI view update.
    if delivery != nil { armDisplay() }
  }

  // Allocate the native source while waiting for the first answer. Creating
  // it on the first text delta can take most of an 8 ms frame on a cold link.
  func prepare() {
    guard link == nil, let view else { return }
    DispatchQueue.main.async { [weak self, weak view] in
      guard let self, let view, self.view === view, self.link == nil else { return }
      self.armDisplay()
    }
  }

  private func armDisplay() {
    guard let view, !view.isHiddenOrHasHiddenAncestor, let window = view.window,
      window.isVisible, !window.isMiniaturized, let screen = window.screen else { return }
    if link == nil {
      let target = Tick()
      target.clock = self
      let source = view.displayLink(target: target, selector: #selector(Tick.fire(_:)))
      source.isPaused = true
      link = source
      source.add(to: .main, forMode: .common)
    }
    let now = CACurrentMediaTime()
    if requestedRate == 0 || lastScreen !== screen || now >= nextPolicyCheck {
      nextPolicyCheck = now + 1
      lastScreen = screen
      let process = ProcessInfo.processInfo
      let rate = StreamRate.target(screen: screen.maximumFramesPerSecond,
        preference: UserDefaults.standard.integer(forKey: "Tandem.streamRate"),
        lowPower: process.isLowPowerModeEnabled, hot: process.thermalState.rawValue >= 2)
      if requestedRate != rate {
        let target = Float(rate)
        link?.preferredFrameRateRange = CAFrameRateRange(
          minimum: min(30, target), maximum: target, preferred: target)
        requestedRate = rate
      }
    }
    if delivery != nil { link?.isPaused = false }
  }
  #else
  func bind(_ next: NSView?) { view = next }
  func prepare() {}
  #endif

  // Only pace text while the user is following the visible answer. A timer
  // fallback, a hidden page or a reader scrolling up always drains at once.
  var visibleRate: Int {
    #if canImport(AppKit)
      guard requestedRate > 0, let view, !view.isHiddenOrHasHiddenAncestor,
        let window = view.window, !window.inLiveResize, window.occlusionState.contains(.visible),
        !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return 0 }
      if let scroll = view as? NSScrollView, let document = scroll.documentView,
        document.bounds.maxY - scroll.documentVisibleRect.maxY > 3 { return 0 }
      return requestedRate
    #else
      return 0
    #endif
  }

  func schedule(suspended: Bool, _ action: @escaping (Bool) -> Void) {
    guard delivery == nil else { return }
    delivery = action
    // A view may disappear, be occluded or change displays after arming.
    // Coalesce work on a cached, hidden tab without waking the display.
    // A headless transport still uses the original 16 ms deadline.
    // Count the batch from the first delta. Starting the sleep only when
    // this task gets a turn would add any backlog on the main actor.
    var delay = suspended ? 100 : 16
    #if canImport(AppKit)
      if !suspended {
        armDisplay()
        if link?.isPaused == false { delay = 40 }
        else if view?.isHiddenOrHasHiddenAncestor == true { delay = 32 }
      }
    #endif
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(delay))
    fallback = Task { [weak self] in
      do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
      guard !Task.isCancelled else { return }
      self?.deliver()
    }
  }

  private func deliver(onDisplay: Bool = false) {
    let action = delivery
    cancel()
    action?(onDisplay)
  }

  func cancel() {
    guard delivery != nil else { return }
    delivery = nil
    fallback?.cancel()
    fallback = nil
    #if canImport(AppKit)
      link?.isPaused = true
    #endif
  }
}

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
  fileprivate func invalidate() { storage = nil }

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
  var approval: String { self == .fullAccess ? "never" : "on-request" }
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
  @Published fileprivate(set) var value = 0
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

  fileprivate func reset() {
    history.removeAll()
    bytes = 0
    begin()
  }

  fileprivate func begin(_ turn: String = "") {
    owner = turn
    phase = .waiting
    if !turn.isEmpty, let prior = history.firstIndex(where: { SourceText.identical($0.turn, turn) }) {
      evict(prior)
    }
    if !text.isEmpty { text = "" }
  }

  fileprivate func replace(_ value: String, for turn: String) {
    guard !turn.isEmpty, SourceText.identical(owner, turn) else { return }
    phase = .live
    guard !SourceText.identical(text, value) else { return }
    text = value
  }

  fileprivate func complete(_ turn: String) {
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

@MainActor final class Chat: ObservableObject, Identifiable {
  weak var workspace: Model?
  weak var readingStore: ReadingStore?
  let id = UUID()
  weak var meter: Meter? {
    didSet {
      guard oldValue !== meter else { return }
      pauseQueue()
      speedOverride = nil
      turnDiff.reset()
      quotaAccount = meter?.account
      #if canImport(AppKit)
        accountObserver = meter?.accountInvalidated.sink { [weak self] in self?.invalidateLogin() }
      #endif
    }
  }
  #if canImport(AppKit)
    private var accountObserver: AnyCancellable?
  #endif
  private var quotaAccount: Int?
  @Published private(set) var requiresAccountConfirmation = false

  // Keep the original transport for the in-flight turn and its approvals.
  // A new login must not adopt the tab merely by opening a new CLI.
  func invalidateLogin() {
    guard codex, !ended else { return }
    pauseQueue()
    speedOverride = nil
    clearSharedArrival()
    sharedAnchor = ""
    requiresAccountConfirmation = true
    turnDiff.reset()
    recovery?.cancel()
    recovery = nil
    syncing?.cancel()
    idleWriter?.cancel()
    guard !running, requests.isEmpty else { return }
    retireConnection()
    link = .offline
    let notice = isLocalFirstDraft
      ? "账号已切换。继续后仍需手动发送。"
      : "账号已切换。请在原账号的最近会话中重新选择此会话，草稿已保留。"
    if !error.contains(notice) { error = error.isEmpty ? notice : error + "\n" + notice }
  }

  // No server row exists before the first send. Only the explicit composer
  // action may move this local draft to a fresh connection.
  var isLocalFirstDraft: Bool {
    codex && sessionID.isEmpty && lines.isEmpty && !running && !attached
      && activeTurn.isEmpty && pendingUser == nil && uncertainTurn == nil
      && !sent && requests.isEmpty && !awaitingSupplement
  }

  func continueFirstDraft() async {
    guard requiresAccountConfirmation, isLocalFirstDraft else { return }
    confirmLogin()
    guard !requiresAccountConfirmation else { return }
    #if canImport(AppKit)
      workspace?.previousLoginTabs.remove(id)
    #endif
    opened = true
    await open()
  }

  func confirmLogin() {
    guard requiresAccountConfirmation, !ended, !running, !changingConnection,
      !archiving, !loadingOlder, requests.isEmpty, !rpc.connected else { return }
    quotaAccount = meter?.account
    resetConnection()
    requiresAccountConfirmation = false
    opened = false
    link = .normal
  }
  private(set) var rpc = RPC()
  let engine: Engine
  @Published private(set) var cwd: String
  // Keep only the open tab. The inspector owns the transient file data.
  @Published var inspector: InspectorTab?
  @Published var title: String
  @Published var sessionID: String {
    didSet {
      if !SourceText.identical(oldValue, sessionID) {
        pauseQueue()
        if !oldValue.isEmpty { speedOverride = nil }
        clearSharedArrival()
        sharedAnchor = ""
        turnDiff.reset()
      }
    }
  }
  // Publish a scalar so appending to uniquely held storage doesn't copy
  // every historical Line through @Published's get/set accessor.
  let transcript = TranscriptRevision()
  var revision: Int { transcript.value }
  private(set) var textAppends = TextAppendRange()
  // A revision barrier, not a boolean "last change": two events may
  // straddle an unrelated replacement before the next display frame.
  private(set) var toolBarrier = 0
  // Publish command output and transient plan changes only to Activity.
  let commandOutput = TranscriptRevision()
  let turnDiff = TurnDiff()
  private(set) var turnPlan: TurnPlan?
  private func updatePlan(_ plan: TurnPlan?) {
    guard plan != turnPlan else { return }
    turnPlan = plan
    commandOutput.value &+= 1
  }
  private enum LineEdit {
    case structural, newReply, reply(String), toolSuffix, commandOutput, toolsAndReply, revisedReply
  }
  private var nextEdit = LineEdit.structural
  // A superset of loaded turns, only while row IDs are known unique.
  // Disjoint pages cannot repeat an old ID. A hit proves nothing.
  // Reuse it only when the next edit also proves unique IDs and coverage.
  private var loadedTurns: Set<Substring>?
  // Releasing the set doesn't change row identity. Keep only the fact that
  // IDs were checked, so reattaching needn't also build a set of all rows.
  private var verifiedUniqueRows = false
  // Set immediately before a verified mutation. Consume before publishing,
  // so a synchronous observer can never borrow the previous edit's proof.
  private var identifiedEdit = false
  private func includeRowID(_ row: Line, checked: Bool) {
    guard verifiedUniqueRows else { return }
    // A miss in upsert already proved this full ID is new. An unsearched
    // prompt (local or echoed) needs a whole turn absent from the index.
    let fresh = loadedTurns?.insert(row.turnKey).inserted == true
    identifiedEdit = checked || fresh
  }
  // Loading may precede the first window. Once presented, only retain
  // the index for the current owner, even if a pending read completes later.
  private var awaitingFirstView = true
  private var canKeepTurnIndex: Bool {
    !ended && (awaitingFirstView || flushClock.view != nil)
  }
  #if STREAM_TEST
    var indexedTurnCount: Int? { loadedTurns?.count }
  #endif
  // Valid for one exact revision only. Every other edit invalidates it.
  private(set) var prependedCount = 0
  // One earlier page may arrive while tools are running or while their
  // answer is streaming. Save the bounds preceding it, never the old rows.
  private var activePage: (version: Int, count: Int, before: TextAppendRange, tools: Int,
    reply: Int, overlap: Int)?
  func prependedForReply(since stamp: Int) -> Int {
    guard let page = activePage, running, !ended, stamp < page.version,
      lines.last?.kind == .agent, let id = lines.last?.id,
      stamp &+ 1 == page.version || page.before.accepts(id, since: stamp),
      page.version == revision || textAppends.accepts(id, since: page.version)
    else { return 0 }
    return page.count
  }
  // A tail already on screen can be replaced, but only if the edits
  // before and after this page were confined to that answer and its tools.
  func prependedForTail(since stamp: Int) -> (count: Int, revised: Bool)? {
    guard let page = activePage, !ended, verifiedUniqueRows, lines.last?.kind == .agent,
      running || (lastStatus == "completed" && !lastTurnID.isEmpty),
      stamp >= page.reply, stamp < page.version, replyTailBarrier == page.version
    else { return nil }
    // The page itself resets both bounds. A correction can occur on
    // either side of it. Do not assume equal byte counts mean equal text.
    return (page.count, stamp < page.overlap || overlapBarrier != page.version)
  }
  func prependedForTools(since stamp: Int) -> Int {
    guard let page = activePage, !ended, verifiedUniqueRows, stamp < page.version,
      let last = lines.last else { return 0 }
    if last.kind != .agent {
      return running && stamp >= page.tools && toolBarrier == page.version ? page.count : 0
    }
    // At most one first reply may follow the already displayed tool prefix.
    // The tools can change until that insertion. Only edits to this reply
    // and its immediately preceding tools can cross the remaining interval.
    let inserted = insertedReplyRevision
    guard stamp < inserted, running || (lastStatus == "completed" && !lastTurnID.isEmpty)
    else { return 0 }
    if inserted < page.version {
      guard stamp >= toolsBeforeReply, page.reply == inserted, replyTailBarrier == page.version
      else { return 0 }
    } else {
      guard inserted > page.version, stamp >= page.tools, toolsBeforeReply == page.version,
        replyTailBarrier == inserted else { return 0 }
    }
    return page.count
  }

  private(set) var promptReceipt: PromptReceipt?
  // Only upsert's verified miss can introduce this revision.
  private(set) var insertedReplyRevision = -1
  // Before that insertion, distinguish a pending append to the previous
  // reply from changes confined to the trailing tools. Neither interval
  // can extend across a replacement or a second reply insertion.
  private(set) var replyBarrier = 0
  private(set) var toolsBeforeReply = 0
  private var lastTailEdit = 0
  // Since this revision only the tools immediately preceding the final
  // answer and appends to that same answer may have changed.
  private(set) var overlapBarrier = 0
  // Same tail, but allow replacement of the final answer's text. Anything
  // older than overlapBarrier must recheck the full answer, not append.
  private(set) var replyTailBarrier = 0
  // An output edit has two independent properties: who needs notifying,
  // and which rows are safe to patch after skipped frames. A command can
  // finish here but cannot change identity, type or grouping.
  private var firstOutput: Int?
  private(set) var earlierOutput = (base: 0, first: Int.max)
  // May cross one insertion and corrections of that still unseen answer.
  // The ordinary output range must never cross such a correction.
  private(set) var liveInsertion = (base: 0, first: Int.max)
  var lines: [Line] = [] {
    didSet {
      prependedCount = 0
      let keepIndex = identifiedEdit
      identifiedEdit = false
      let edit = nextEdit
      nextEdit = .structural
      let next = revision &+ 1
      if let first = firstOutput {
        earlierOutput.first = min(earlierOutput.first, first)
        liveInsertion.first = min(liveInsertion.first, first)
        firstOutput = nil
      } else {
        switch edit {
        case .reply: break
        case .newReply, .revisedReply:
          if case .newReply = edit { liveInsertion = earlierOutput }
          earlierOutput = (next, .max)
        default:
          earlierOutput = (next, .max)
          liveInsertion = earlierOutput
        }
      }
      switch edit {
      case .reply(let id):
        textAppends.record(revision: next, appending: id)
        toolBarrier = next
      case .commandOutput:
        overlapBarrier = next
        replyTailBarrier = next
        textAppends.record(revision: next, appending: nil)
        commandOutput.value &+= 1
      case .structural, .newReply, .toolSuffix, .toolsAndReply, .revisedReply:
        if !keepIndex {
          loadedTurns = nil
          verifiedUniqueRows = false
        } else if loadedTurns != nil, !canKeepTurnIndex {
          loadedTurns = nil
        }
        textAppends.record(revision: next, appending: nil)
        switch edit {
        case .toolsAndReply, .revisedReply:
          // Changes to this answer and its tools cannot be carried across
          // another insertion. A correction also invalidates append-only reuse.
          if case .revisedReply = edit { overlapBarrier = next }
          lastTailEdit = next
          toolBarrier = next
        default:
          overlapBarrier = next
          replyTailBarrier = next
          if case .structural = edit {
            activePage = nil
            replyBarrier = next
            toolBarrier = next
          } else if case .newReply = edit {
            replyBarrier = max(replyBarrier, insertedReplyRevision, lastTailEdit)
            toolsBeforeReply = toolBarrier
            insertedReplyRevision = next
            toolBarrier = next
          }
        }
        objectWillChange.send()
      }
      transcript.value &+= 1
    }
  }
  @Published var earlier = ""
  @Published var loadingOlder = false
  @Published var olderError = ""
  @Published var historyReady = false
  @Published var lastStatus = ""
  let durations = TurnValues<Int>()
  let completionTimes = TurnValues<Date>()
  private var pendingText = [String: String]()
  private var burst = ReplyBurst()
  private let flushClock = DeltaClock()
  private var usageTask: Task<Void, Never>?
  private var generation = 0
  @Published private var opening = false
  @Published var archiving = false
  private var idleWriter: Task<Void, Never>?
  var changingConnection: Bool { opening || recovery != nil }

  private var stopDeadline: Task<Void, Never>?
  private var interruptSent = false
  @Published private(set) var link = AgentLink.normal
  var needsHistoryRestore: Bool { link == .missingHistory }
  private(set) var usesFullHistory = false
  private var recovery: Task<Void, Never>?
  private var syncing: Task<Void, Never>?
  private var lastChecked: Date?
  private(set) var lastTurnID = ""
  private var submission = 0
  private var finalized = Set<String>()
  // Pre-existing and disconnected turns cannot own a later submission.
  // Only a matching history result can settle an interrupted turn.
  private var retiredTurns = Set<String>()
  // nil = no interruption. An empty ID means the start was never acknowledged.
  private var uncertainTurn: String?
  private(set) var pendingUser: Line?
  // The outgoing line is trimmed. Restore the original source on failure,
  // including leading indentation and trailing line breaks.
  private var pendingDraft = ""
  private var sent = false
  // Running includes thread/start and thread/resume. Until turn/start is
  // sent, a replayed turn cannot own this draft or request its approval.
  private var waitingToSend: Bool { !sent && pendingUser != nil }
  func setStreamingView(_ view: NSView?) {
    guard !ended else { return }
    awaitingFirstView = false
    if view == nil { loadedTurns = nil }
    flushClock.bind(view)
    if running && view != nil { flushClock.prepare() }
  }
  func clearStreamingView(_ view: NSView) {
    if flushClock.view === view { setStreamingView(nil) }
  }
  private func enqueue(_ text: String, for key: String) {
    pendingText[key, default: ""] += text
    scheduleText()
  }
  private func scheduleText() {
    // The active workspace can still contain many detached background
    // conversations. Rebinding a view re-arms the outstanding display tick.
    let suspended = workspace.map {
      $0.workspaceSuspended || ($0.chat !== self && flushClock.view == nil)
    } ?? false
    flushClock.schedule(suspended: suspended) { [weak self] onDisplay in
      self?.flushText(onDisplay: onDisplay)
    }
  }
  private func burstCut(_ text: String) -> String.Index? {
    guard running, !stopping, burst.candidate(text), workspace?.workspaceSuspended != true else { return nil }
    return burst.cut(text, rate: flushClock.visibleRate)
  }
  func flushText() {
    flushText(onDisplay: false)
  }
  private func flushText(onDisplay: Bool) {
    flushClock.cancel()
    if onDisplay, pendingText.count == 1, let (key, text) = pendingText.first,
      let last = lines.indices.last, lines[last].kind == .agent, lines[last].id == key,
      let cut = burstCut(text) {
      pendingText[key] = String(text[cut...])
      scheduleText()
      nextEdit = .reply(key)
      lines[last].text.append(contentsOf: text[..<cut])
      return
    }
    burst = ReplyBurst()
    guard !pendingText.isEmpty else { return }
    if pendingText.count == 1, let (key, text) = pendingText.first,
      let last = lines.indices.last, lines[last].kind == .agent, lines[last].id == key {
      pendingText.removeAll(keepingCapacity: true)
      nextEdit = .reply(key)
      lines[last].text.append(text)
      return
    }
    // Admit a trailing tool run with at most one answer after it. Every
    // key must resolve within this suffix before modifying anything.
    if let last = lines.indices.last, lines[last].kind == .tool || lines[last].kind == .agent {
      let answer = lines[last].kind == .agent
      var changes = [(Int, String)]()
      var missing = pendingText
      if answer, let text = missing.removeValue(forKey: lines[last].id) { changes.append((last, text)) }
      for i in lines.indices.reversed().dropFirst(answer ? 1 : 0) {
        guard lines[i].kind == .tool else { break }
        if let text = missing.removeValue(forKey: lines[i].id) { changes.append((i, text)) }
        if missing.isEmpty {
          // Starting or completing a tool still broadcasts the structural
          // change. Only a batch of existing shell output can stay local.
          if answer {
            nextEdit = .toolsAndReply
          } else {
            nextEdit = changes.allSatisfy { lines[$0.0].activity?.kind == .shell }
              ? .commandOutput : .toolSuffix
          }
          applyPendingOutput(changes)
          return
        }
      }
    }
    // Resolve all keys against the same snapshot. Editing in place after
    // lookup avoids copying an entire long transcript for each flush.
    var changes = [(Int, String)]()
    for (key, text) in pendingText {
      if let i = lines.lastIndex(where: { $0.id == key }) { changes.append((i, text)) }
    }
    applyPendingOutput(changes)
  }
  private func applyPendingOutput(_ changes: [(Int, String)]) {
    if changes.count == pendingText.count, changes.allSatisfy({ i, _ in
      lines[i].kind == .agent
        || (lines[i].kind == .tool && lines[i].activity?.kind == .shell
          && lines[i].activity?.state == .active)
    }) {
      firstOutput = changes.lazy.map { $0.0 }.min()
    }
    pendingText.removeAll(keepingCapacity: true)
    identifiedEdit = true  // Mutates only text at already resolved positions.
    Self.applyOutput(changes, to: &lines)
  }
  private static func applyOutput(_ changes: [(Int, String)], to lines: inout [Line]) {
    for (index, text) in changes { lines[index].text += text }
  }
  @discardableResult
  func accept(_ page: HistoryPage) -> Bool {
    applyHistory(page, prepared: nil, snapshot: false)
  }
  private func prepareHistory(_ page: HistoryPage) async -> HistoryPage.Prepared? {
    guard !page.lines.isEmpty, lines.count >= 4096 || page.lines.count >= 512 else { return nil }
    return await page.preparing(lines, unique: verifiedUniqueRows, revision: revision)
  }
  private func applyHistory(_ page: HistoryPage, prepared: HistoryPage.Prepared?, snapshot: Bool = true) -> Bool {
    guard !page.lines.isEmpty || lines.isEmpty else { return false }
    if snapshot { noteSharedSnapshot(page) }
    // Do not move the cursor forward past pages that were already read.
    let keepCursor =
      !lines.isEmpty && !page.next.isEmpty
      && lines.first.map { !page.turnIDs.contains($0.turnID) } == true
    generation &+= 1
    if !keepCursor && !SourceText.identical(earlier, page.next) { earlier = page.next }
    if !olderError.isEmpty { olderError = "" }
    durations.merge(page.durations) { _, fresh in fresh }
    completionTimes.merge(page.results.compactMapValues(\.completedAt)) { _, fresh in fresh }
    if !running && page.turnIDs.last != lastTurnID { turnDiff.begin() }
    lastTurnID = page.turnIDs.last ?? ""
    // A read before turn/start can already include an interrupted request
    // whose ID we never received. Even with an unknown status it cannot
    // own a later send. Live refreshes can still describe the current turn.
    if running && !waitingToSend {
      retiredTurns.formUnion(page.turnIDs.filter { page.results[$0]?.terminal == true })
    } else {
      retiredTurns.formUnion(page.turnIDs)
    }
    let status = uncertainTurn == nil ? page.status : "unknown"
    if !SourceText.identical(lastStatus, status) { lastStatus = status }
    let change: HistoryPage.Tail?
    if let prepared, prepared.revision == revision {
      change = prepared.tail
    } else {
      // Direct previews are synchronous. A metadata observer may also
      // have replaced the rows since the caller's last revision check.
      change = page.reconciledTail(with: lines, unique: verifiedUniqueRows)
    }
    if let tail = change {
      let prior = revision
      if tail.start == 0 {
        lines = tail.lines
      } else {
        lines.replaceSubrange(tail.start..., with: tail.lines)
      }
      if revision == prior &+ 1 {
        verifiedUniqueRows = tail.unique
        if !earlier.isEmpty && canKeepTurnIndex { loadedTurns = tail.initial }
      }
    }
    if earlier.isEmpty || !canKeepTurnIndex { loadedTurns = nil }
    return true
  }
  // A reconnect can replace the snapshot while the old page is in flight.
  // Callers tracking cursor progress must only count pages we accepted.
  @discardableResult
  func older() async -> Bool {
    guard codex, !ended, !earlier.isEmpty, !loadingOlder, historyReady, ready else { return false }
    let stamp = generation, source = rpc
    loadingOlder = true
    if !olderError.isEmpty { olderError = "" }
    defer {
      loadingOlder = false
      if !ready { releaseUnavailable(source) }
    }
    do {
      let page = try await HistoryPage.read(source, id: sessionID, before: earlier)
      guard !ended, stamp == generation else { return false }
      prepend(page)
      return true
    } catch {
      if !ended && stamp == generation { olderError = error.localizedDescription }
      return false
    }
  }

  func prepend(_ page: HistoryPage) {
    // An overlapping older page must not retire the live turn.
    for id in page.turnIDs where id != activeTurn { retiredTurns.insert(id) }
    durations.merge(page.durations) { current, _ in current }
    completionTimes.merge(page.results.compactMapValues(\.completedAt)) { current, _ in current }
    if !SourceText.identical(earlier, page.next) { earlier = page.next }
    defer { if earlier.isEmpty || !canKeepTurnIndex { loadedTurns = nil } }
    guard !page.lines.isEmpty else { return }

    let turns = Set(page.lines.map(\.turnKey))
    let affected = turns.union(page.durations.keys.map { $0[...] })
    func separate() -> Bool {
      guard let loadedTurns, !loadedTurns.contains("generated") else { return false }
      return loadedTurns.isDisjoint(with: affected)
    }
    // After a release, visit the current rows without storing any keys.
    // On rebind, the same scan can reconstruct the index for the next page.
    func scanTurns(retain: Bool) -> Bool {
      var keys = Set<Substring>()
      var previous: Substring?
      for i in lines.indices {
        let id = lines[i].id
        if let previous, Line.hasTurnPrefix(id, previous) { continue }
        let key = lines[i].turnKey
        if retain { keys.insert(key) }
        else if key == "generated" || affected.contains(key) { return false }
        previous = key.endIndex == id.endIndex ? nil : id[...key.endIndex]
      }
      if retain {
        loadedTurns = keys
        return separate()
      }
      return true
    }

    let mayRebuild = loadedTurns == nil && !earlier.isEmpty && canKeepTurnIndex
    // A page of replies cannot supply a missing question or extend a
    // tool group at a settled reply boundary. Require a terminal result
    // for every declared reply turn as well as turn separation.
    let startsWithUser = lines.first?.kind == .user
    let independentStart = startsWithUser || (
      codex && (verifiedUniqueRows || running) && lines.first?.kind == .agent
        && page.lines.allSatisfy { $0.kind == .agent }
        && turns.allSatisfy { page.results[String($0)]?.terminal == true })
    let disjoint = loadedTurns == nil && verifiedUniqueRows && independentStart
      ? scanTurns(retain: mayRebuild) : separate()
    var ids = disjoint ? Set<String>() : Set(lines.map(\.id))
    let unique = disjoint || ids.count == lines.count
    // Check even a disjoint page for repeated IDs within the page.
    let prefix = page.lines.filter { ids.insert($0.id).inserted }
    guard !prefix.isEmpty else { return }

    // Project the prefix alone only when the old question, tools, duration
    // labels and generated images cannot depend on the new page.
    var independent = unique && prefix.count == page.lines.count && independentStart
      && !affected.contains("generated") && !affected.contains("")
    if independent && !disjoint {
      let rebuilt = mayRebuild && loadedTurns == nil && scanTurns(retain: true)
      independent = rebuilt || !lines.contains {
        affected.contains($0.turnKey) || $0.id.hasPrefix("generated/")
      }
    }
    if !earlier.isEmpty { loadedTurns?.formUnion(turns) }
    let prior = revision, covered = loadedTurns, before = textAppends, active = running
    let beforeTools = toolBarrier, beforeReply = replyTailBarrier, beforeOverlap = overlapBarrier
    lines.insert(contentsOf: prefix, at: 0)
    if revision == prior &+ 1 {
      verifiedUniqueRows = unique
      loadedTurns = covered
      if independent {
        // Keep the original single-revision contract for settled pages.
        if !active || startsWithUser { prependedCount = prefix.count }
        // A resumed answer may already have been present in history.
        if codex, active || (lastStatus == "completed" && !lastTurnID.isEmpty
          && lines.last?.kind == .agent) {
          activePage = (revision, prefix.count, before, beforeTools, beforeReply, beforeOverlap)
        }
      }
    }
  }

  @Published var draft = "" {
    didSet { clearDraftNoticesIfEmpty() }
  }
  @Published var ready = false
  var opened = false
  var changed: ((String) -> Void)?
  @Published var mode: CodexMode = .readOnly {
    didSet { if oldValue != mode { pauseQueue() } }
  }
  @Published var contextUsed: Int?
  @Published var contextMax: Int?
  @Published var tokenTotal: Int?
  // A maintenance turn uses the same transport and stop path, but it
  // must not clear the last task's patch or send another completion alert.
  var automaticCompaction = false
  @Published var running = false {
    didSet {
      if running && !oldValue {
        if !automaticCompaction { turnDiff.begin(activeTurn) }
        activePage = nil
        flushClock.prepare()
      } else if !running && !automaticCompaction && lastStatus != "completed" {
        turnDiff.begin()
        activePage = nil
      }
    }
  }
  var sandbox: String { mode.sandbox }
  func usage(_ p: JSON) {
    let value = p.obj("tokenUsage")
    contextUsed = value.obj("last")["totalTokens"] as? Int
    contextMax = value["modelContextWindow"] as? Int
    tokenTotal = value.obj("total")["totalTokens"] as? Int
  }
  @Published var stopping = false
  @Published var error = ""
  @Published var choices: [Choice] = [] {
    didSet { if choice?.supportsFast != true { speedOverride = nil } }
  }
  @Published var selected = "" {
    didSet {
      if !SourceText.identical(oldValue, selected) {
        pauseQueue()
        speedOverride = nil
      }
    }
  }
  // Never persist a paid choice or change the thread shared with another client.
  // An untouched tab inherits its server tier. Explicitly turning Fast off
  // requests standard speed even if a different client selected Fast.
  @Published private(set) var fastMode = false
  private var speedOverride: String? {
    didSet {
      guard oldValue != speedOverride else { return }
      pauseQueue()
      fastMode = speedOverride == "priority"
    }
  }
  @discardableResult func setFastMode(_ enabled: Bool) -> Bool {
    guard codex, ready, !ended, !archiving, !requiresAccountConfirmation,
      !running || !activeTurn.isEmpty, quotaAccount == meter?.account, !selected.isEmpty,
      choice?.supportsFast == true else { return false }
    speedOverride = enabled ? "priority" : "default"
    return true
  }
  @Published var photos: [Attachment] = [] {
    didSet { clearDraftNoticesIfEmpty() }
  }
  // A failed paste must not replace a send error or hide Reconnect.
  @Published var imageImportError = ""
  private func clearDraftNoticesIfEmpty() {
    guard draft.isEmpty && photos.isEmpty else { return }
    if !supplementNotice.isEmpty { supplementNotice = "" }
    if !imageImportError.isEmpty { imageImportError = "" }
  }
  // Keep paste order local to the draft, even if its editor is unmounted.
  @Published private(set) var importingImages = false
  private var imageImports = [@MainActor () async -> Void]()
  private var imageImporter: Task<Void, Never>?
  func enqueueImageImport(_ job: @escaping @MainActor () async -> Void) {
    guard !ended else { return }
    imageImports.append(job)
    guard imageImporter == nil else { return }
    imageImporter = Task { [weak self] in
      // Cancellation retires this drain before a replacement can start.
      // A late decode must neither take its jobs nor clear its busy flag.
      while !Task.isCancelled, let next = self?.nextImageImport() {
        await next()
      }
    }
    importingImages = true
  }
  private func nextImageImport() -> (@MainActor () async -> Void)? {
    if !imageImports.isEmpty { return imageImports.removeFirst() }
    imageImporter = nil
    importingImages = false
    return nil
  }
  func cancelImageImports() {
    guard let imageImporter else { return }
    imageImporter.cancel()
    self.imageImporter = nil
    imageImports.removeAll()
    importingImages = false
  }
  @Published var effort = "" {
    didSet { if !SourceText.identical(oldValue, effort) { pauseQueue() } }
  }
  var choice: Choice? { choices.first { $0.id == selected } }
  private var hasMessageContent: Bool {
    !photos.isEmpty || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }
  var canSend: Bool {
    ready && !requiresAccountConfirmation && !archiving && !running && !importingImages && hasMessageContent
  }
  var manualModel = false
  var manualEffort = false
  @Published var origin = "会话"
  var effortLabel: String {
    if effort.isEmpty { return "强度未返回" }
    return manualEffort || origin == "会话" ? effort : "\(effort) · \(origin)"
  }
  func select(_ model: String, preferred: String = "") {
    guard selected != model else { return }
    selected = model
    manualModel = true
    if !preferred.isEmpty {
      setEffort(preferred)
    } else if choice?.levels.contains(effort) != true {
      effort = ""
      manualEffort = false
    }
  }
  func setEffort(_ value: String) {
    if !manualEffort { pauseQueue() }
    effort = value
    manualEffort = true
  }
  // A restored tab may predate a directory change made by another client.
  // Only the attached server can move it, never a cached sidebar entry.
  private func syncSharedDirectory(_ path: String) {
    guard rpc.shared, !ended, !requiresAccountConfirmation, !sessionID.isEmpty,
      path.hasPrefix("/"), !path.utf8.contains(0), !SourceText.identical(path, cwd) else { return }
    pauseQueue()
    inspector = nil
    cwd = path
    workspace?.scheduleSave()
  }
  func readSettings(_ thread: JSON, reply: JSON = [:]) {
    if thread.str("id") == sessionID {
      syncSharedDirectory(reply["cwd"] as? String ?? thread.str("cwd"))
    }
    let name = reply.str("model").isEmpty ? thread.str("model") : reply.str("model")
    let level =
      reply.str("reasoningEffort").isEmpty
      ? thread.str("reasoningEffort") : reply.str("reasoningEffort")
    if !manualModel && !SourceText.identical(selected, name) { selected = name }
    if !manualEffort {
      let next = manualModel && selected != name && choice?.levels.contains(level) != true ? "" : level
      if !SourceText.identical(effort, next) { effort = next }
      if origin != "会话" { origin = "会话" }
    }
  }
  private var selectedOverrides: [String: String] {
    var result = [String: String]()
    if manualModel { result["model"] = selected }
    if manualEffort { result["effort"] = effort }
    if let speedOverride { result["serviceTierForTurn"] = speedOverride }
    return result
  }
  func overrides() -> JSON { selectedOverrides }
  func payload(_ question: String, _ pics: [Attachment]) -> [JSON] {
    Self.payload(question, pics, codex: codex)
  }
  nonisolated private static func payload(_ question: String, _ pics: [Attachment], codex: Bool) -> [JSON] {
    var result = pics.map { $0.input(codex: codex) }
    if !question.isEmpty { result.append(["type": "text", "text": question]) }
    return result
  }
  @Published var requests: [Consent] = [] {
    didSet {
      // Reordering requests preserves their forms. Reusing a wire ID can
      // replace a card, so only the same form instance keeps its answers.
      for request in oldValue {
        if let form = request.form, !requests.contains(where: { $0.form === form }) {
          form.invalidate()
        }
      }
    }
  }
  var activeTurn = "" {
    willSet {
      // A user may already have typed a supplement by the time the CLI
      // supplies the first turn ID. No other view update is guaranteed.
      if activeTurn.isEmpty && !newValue.isEmpty && (!draft.isEmpty || !photos.isEmpty) { objectWillChange.send() }
    }
    didSet {
      if oldValue != activeTurn, turnPlan != nil { updatePlan(nil) }
      if !activeTurn.isEmpty, !automaticCompaction, !SourceText.identical(oldValue, activeTurn) {
        turnDiff.begin(activeTurn)
      }
      if oldValue.isEmpty && !activeTurn.isEmpty {
        restoreFailedSupplements()
        if pendingQueued != nil { workspace?.scheduleSave() }
      }
    }
  }
  var promptID = "", agyStream = "", agyConfigKey = ""
  var attached = false, ended = false, appliedModel = ""
  var codex: Bool { engine == .codex }
  init(_ engine: Engine, _ session: Session?, _ path: String) {
    self.engine = engine
    cwd = path
    sessionID = session?.id ?? ""
    title = session?.title ?? "新对话"
    bindRPC()
  }
  // A per-tab navigation hint, independent of the sidebar's read receipt.
  // Never retain message content or infer which device sent a shared item.
  @Published private(set) var sharedArrival: String?
  private var sharedAnchor = ""
  func clearSharedArrival() {
    if sharedArrival != nil { sharedArrival = nil }
  }
  private func noteSharedArrival(_ row: Line) {
    guard rpc.shared, codex, ready, attached, sharedArrival == nil, !ended,
      !requiresAccountConfirmation, !sessionID.isEmpty, !activeTurn.isEmpty,
      row.kind != .tool, !row.id.hasSuffix("/"), SourceText.identical(row.turnID, activeTurn),
      !row.text.isEmpty || !row.photos.isEmpty,
      let workspace, workspace.chat !== self || !workspace.workspaceIsFront else { return }
    sharedArrival = row.id
  }

  // A suspended tab can miss every live event. Only advance beyond a known
  // turn in an authoritative shared snapshot. Previews, earlier pages,
  // renumbered items and replays of the same turn do not establish a gap.
  private func noteSharedSnapshot(_ page: HistoryPage) {
    guard rpc.shared, !requiresAccountConfirmation, !ended else {
      clearSharedArrival()
      sharedAnchor = ""
      return
    }
    defer { sharedAnchor = page.turnIDs.last ?? "" }
    if let id = sharedArrival, let slash = id.firstIndex(of: "/"),
      page.results[String(id[..<slash])] != nil,
      !page.lines.contains(where: { SourceText.identical($0.id, id) }) {
      clearSharedArrival()
    }
    let anchor = uncertainTurn ?? sharedAnchor
    guard sharedArrival == nil, workspace != nil, !anchor.isEmpty, page.turnIDs.last != anchor,
      let previous = page.turnIDs.lastIndex(where: { SourceText.identical($0, anchor) })
    else { return }
    let newer = Set(page.turnIDs[(previous + 1)...].filter { !retiredTurns.contains($0) })
    guard !newer.isEmpty, let first = page.lines.first(where: {
      $0.kind != .tool && !$0.id.hasSuffix("/") && (!$0.text.isEmpty || !$0.photos.isEmpty)
        && newer.contains($0.turnID)
    }) else { return }
    sharedArrival = first.id
  }

  // Approvals and deltas may arrive immediately around the resume response,
  // before history preparation has finished. Drain them only on this connection.
  private typealias SharedEvent = (String, JSON, Any?, WireUserMessage?)
  private var joining: [SharedEvent]?
  private func replaySharedEvents(_ events: [SharedEvent]) {
    for (method, params, key, prepared) in events {
      event(method, params, key, prepared: prepared)
    }
  }
  private func adoptSharedTurn(_ id: String) {
    guard !id.isEmpty, !running, !ended, !requiresAccountConfirmation else { return }
    retiredTurns.remove(id)
    if uncertainTurn == id { uncertainTurn = nil }
    lastStatus = ""
    error = ""
    turnProject = ProjectMode.key(cwd)
    running = true
    activeTurn = id
  }

  private func bindRPC() {
    let source = rpc
    rpc.onEvent = { [weak self, weak source] method, params, key in
      guard let self, self.rpc === source, !self.ended else { return }
      self.event(method, params, key)
    }
    rpc.onUserMessage = { [weak self, weak source] method, params, message in
      guard let self, self.rpc === source, !self.ended else { return }
      self.event(method, params, nil, prepared: message)
    }
    #if TANDEM_RUST
      rpc.onDelta = { [weak self, weak source] delta in
        guard let self, self.rpc === source, !self.ended, self.running,
          self.sessionID == delta.threadID, self.acceptTurn(delta.turnID, method: delta.method)
        else { return }
        self.receiveDelta(delta.method, turn: delta.turnID, item: delta.itemID, text: delta.text)
      }
    #endif
    rpc.onLoss = { [weak self, weak source] reason in
      guard let self, self.rpc === source, !self.ended else { return }
      self.receive(.disconnected(reason))
    }
  }

  // In stdio mode each tab owns a CLI. Unsubscribing its listener alone can
  // leave the CLI holding the writer. Reopen through the read-only path.
  func scheduleWriterRelease(after delay: Duration = .seconds(60)) {
    idleWriter?.cancel()
    guard !rpc.shared, !requiresAccountConfirmation, codex, !ended, ready, !sessionID.isEmpty, rpc.connected else { return }
    let source = rpc, ticket = submission, id = sessionID
    idleWriter = Task { [weak self, weak source] in
      do { try await Task.sleep(for: delay) } catch { return }
      // A refresh borrows this RPC without extending the writer's lifetime.
      // Drain it (and any replacement) before checking the turn and connection.
      while !Task.isCancelled, let refresh = self?.syncing {
        await refresh.value
      }
      guard let self, let source, !Task.isCancelled, !ended, ready, !running,
        source === rpc, rpc.connected, ticket == submission, sessionID == id,
        uncertainTurn == nil, requests.isEmpty,
        quotaAccount == meter?.account else { return }
      guard link == .normal, !archiving, !changingConnection, !loadingOlder else {
        scheduleWriterRelease()
        return
      }
      idleWriter = nil
      let priorError = error
      resetConnection()
      await open()
      if ready, !ended, ticket == submission, error.isEmpty { error = priorError }
    }
  }

  func retireConnection() {
    pauseQueue()
    idleWriter?.cancel()
    idleWriter = nil
    attached = false
    rpc.close()
    if ready { ready = false }
  }

  private func resetConnection() {
    retireConnection()
    rpc = RPC()
    bindRPC()
    usesFullHistory = false
    historyReady = false
    error = ""
  }

  // Failed or occupied tabs keep their transcript, but cannot use this
  // process for sending or paging. A retry will allocate a fresh RPC.
  private func releaseUnavailable(_ source: RPC) {
    guard source === rpc, !ready, !running, !loadingOlder, requests.isEmpty else { return }
    attached = false
    source.close()
  }

  func retryReading() {
    guard codex, !ended, !ready, !running, !opening, !loadingOlder, !needsHistoryRestore else { return }
    scheduleRecovery(manual: true)
  }

  // A resume can rebuild Codex's local index. Only the explicit recovery
  // action may do this, never a background refresh or a reconnect.
  func restoreHistory() async {
    guard !requiresAccountConfirmation, !archiving, codex, needsHistoryRestore, !sessionID.isEmpty, !ended, !ready, !running, !opening,
      !loadingOlder, recovery == nil else { return }
    let id = sessionID
    link = .refreshing
    resetConnection()
    await open(restoring: id)
  }

  private func scheduleRecovery(manual: Bool = false) {
    guard !requiresAccountConfirmation, !archiving, codex, !ended, !ready, manual || recovery == nil else { return }
    recovery?.cancel()
    recovery = Task { [weak self] in
      let delays: [Int] = manual ? [0] : [1, 3, 8]
      for index in delays.indices {
        let seconds = delays[index]
        if Task.isCancelled { return }
        self?.link = manual ? .refreshing : .reconnecting(index + 1)
        do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
        guard let self, !self.ended, !Task.isCancelled else { return }
        if self.opening || self.loadingOlder { continue }
        self.resetConnection()
        await self.open()
        guard !self.ended, !Task.isCancelled else { return }
        if self.ready || self.needsHistoryRestore { break }
      }
      guard let self, !Task.isCancelled, !self.ended else { return }
      self.recovery = nil
      if self.link != .occupied && !self.needsHistoryRestore { self.link = self.ready ? .normal : .offline }
      if !self.ready && self.uncertainTurn != nil {
        self.error += " 本轮结果待确认，没有自动重发。"
      }
    }
  }

  // Only reconcile idle sessions. A new prompt, another page read or a new
  // connection makes the outstanding snapshot ineligible to replace live data.
  func reconcile(force: Bool = false) {
    guard codex, !requiresAccountConfirmation, !archiving, !ended, !opening, !running, !loadingOlder, recovery == nil,
      syncing == nil
    else { return }
    if !ready {
      if link == .offline || link == .occupied { retryReading() }
      return
    }
    guard !sessionID.isEmpty, force || Date().timeIntervalSince(lastChecked ?? .distantPast) >= 45
    else { return }
    let stamp = generation
    let ticket = submission
    let rev = revision
    let source = rpc
    let sid = sessionID
    link = .refreshing
    syncing = Task { [weak self] in
      guard let self else { return }
      defer {
        self.syncing = nil
        if self.link == .refreshing { self.link = .normal }
      }
      @MainActor func valid() -> Bool {
        !Task.isCancelled && !self.ended && !self.archiving && self.ready && !self.running && !self.loadingOlder
          && source === self.rpc && self.generation == stamp && self.submission == ticket
          && self.revision == rev && self.sessionID == sid
      }
      guard valid() else { return }
      do {
        let page = try await self.snapshot(source, self.sessionID)
        guard valid() else { return }
        let meta = try await source.call(
          "thread/read",
          ["threadId": self.sessionID, "includeTurns": false], timeout: 10
        ).obj("thread")
        guard valid() else { return }
        guard meta.str("id") == self.sessionID else {
          self.link = .stale
          return
        }
        let prepared = await self.prepareHistory(page)
        guard valid() else { return }
        guard self.applyHistory(page, prepared: prepared) else {
          self.link = .stale
          return
        }
        self.lastChecked = Date()
        self.readSettings(meta)
        if meta.obj("status").str("type") == "active" || page.status == "inProgress" {
          if source.shared {
            self.resetConnection()
            await self.open()
            return
          }
          self.ready = false
          self.link = .occupied
          self.error = "会话仍在执行，请完成后重新连接。"
          self.releaseUnavailable(source)
          return
        }
        // A locally started thread can receive its first authoritative
        // history here without ever opening a saved session.
        if !self.historyReady { self.historyReady = true }
        self.resolveInterruption(page)
      } catch {
        guard valid() else { return }
        if error is RPCTimeout {
          self.receive(.disconnected("同步会话超时，已断开连接。"))
          self.releaseUnavailable(source)
        } else {
          self.link = .stale
        }
      }
    }
  }

  private func snapshot(_ source: RPC, _ sid: String, initial: HistoryPage? = nil) async throws -> HistoryPage {
    let anchor = lastTurnID
    let interrupted = uncertainTurn
    let loadedRevision = revision
    var loaded = lines
    var confirmed: Set<Substring>?
    var scanned = false
    @MainActor func overlaps(_ page: HistoryPage) async throws -> Bool {
      // The index can contain empty turns. Only a miss at the captured
      // revision proves that another page is necessary.
      let turns = page.results.keys.lazy.filter { $0 != interrupted }.map { $0[...] }
      if let confirmed { return !confirmed.isDisjoint(with: turns) }
      guard !loaded.isEmpty else { return false }
      if revision == loadedRevision, let loadedTurns, loadedTurns.isDisjoint(with: turns) {
        return false
      }
      let requested = Set(turns)
      if loaded.count <= 64 {
        return loaded.reversed().contains { requested.contains($0.turnKey) }
      }
      // A two-page refresh doesn't need an index of all historical IDs.
      // On a second miss keep only the keys until this read completes.
      guard let keys = try await Self.scanHistory(loaded, matching: requested, collect: scanned)
      else { return true }
      if scanned {
        confirmed = keys
        loaded = []
      }
      scanned = true
      return false
    }
    @MainActor func fullHistory() async throws -> HistoryPage {
      let thread = try await source.call("thread/read", ["threadId": sid, "includeTurns": true])
        .obj("thread")
      guard thread.str("id") == sid else { throw Issue("会话信息不匹配。") }
      return HistoryPage(thread.rows("turns"))
    }
    var page: HistoryPage
    if usesFullHistory {
      page = try await fullHistory()
    } else {
      do {
        if let initial { page = initial }
        else { page = try await HistoryPage.read(source, id: sid) }
        if initial == nil && page.lines.isEmpty {
          try await Task.sleep(for: .milliseconds(180))
          page = try await HistoryPage.read(source, id: sid)
        }
        // Another client may have added more turns than fit on the first page.
        var cursors = Set<String>()
        while !anchor.isEmpty, !page.turnIDs.contains(anchor), !page.next.isEmpty {
          if try await overlaps(page) { break }
          try Task.checkCancellation()
          guard !ended, source === rpc, cursors.insert(page.next).inserted else {
            throw Issue("历史分页已失效。")
          }
          let prior = try await HistoryPage.read(source, id: sid, before: page.next)
          page.prepend(prior)
        }
      } catch {
        let message = error.localizedDescription.lowercased()
        let gated = message == "thread/turns/list requires experimentalapi capability"
        guard gated ||
          [
            "unknown method", "unsupported method", "method not found", "invalid params",
            "unknown variant",
          ].contains(where: message.contains)
        else { throw error }
        page = try await fullHistory()
        // Older CLIs gate both paging and resume.excludeTurns. Discover
        // that on a read so we never need to retry a mutating resume.
        if source === rpc && !ended { usesFullHistory = true }
      }
    }
    if !anchor.isEmpty && page.results[anchor] == nil {
      throw Issue("最新记录尚未同步，已保留当前对话。")
    }
    if let interrupted, !interrupted.isEmpty, page.results[interrupted] == nil {
      throw Issue("尚未读到本轮记录，已保留当前对话。")
    }
    return page
  }

  // A hit returns nil. A miss returns the requested scratch index, if
  // any. Neither the rows nor the index are written back to the Chat.
  #if compiler(>=6.2)
    @concurrent
  #endif
  nonisolated private static func scanHistory(_ rows: [Line], matching requested: Set<Substring>,
    collect: Bool) async throws -> Set<Substring>? {
    var keys = Set<Substring>()
    var previous: Substring?
    for i in rows.indices.reversed() {
      if i.isMultiple(of: 1024) { try Task.checkCancellation() }
      let id = rows[i].id
      if let previous, Line.hasTurnPrefix(id, previous) { continue }
      let key = rows[i].turnKey
      if requested.contains(key) { return nil }
      if collect { keys.insert(key) }
      previous = key.endIndex == id.endIndex ? nil : id[...key.endIndex]
    }
    return keys
  }

  private func resolveInterruption(_ page: HistoryPage) {
    guard let interrupted = uncertainTurn else { return }
    guard !interrupted.isEmpty, let result = page.results[interrupted], result.terminal else {
      if lastStatus != "unknown" { lastStatus = "unknown" }
      let message = "连接已恢复，但未确认上次任务的结果。请核对记录，任务没有自动重发。"
      if error != message { error = message }
      return
    }
    uncertainTurn = nil
    if !SourceText.identical(lastStatus, page.status) { lastStatus = page.status }
    if !SourceText.identical(error, result.message) { error = result.message }
    changed?(result.label)
  }

  private func checkThread(_ thread: JSON, id: String) throws {
    guard thread.str("id") == id else { throw Issue("会话信息不匹配。") }
    if thread.obj("status").str("type") == "active" {
      link = .occupied
      throw Issue("会话仍在执行，请完成后重新连接。")
    }
  }

  // A migrated paginated rollout can have a preview but no local index.
  // Recheck on a fresh connection before asking Codex to rebuild it. For
  // ordinary conversations, render the first page before reading metadata.
  private func openingHistory(_ source: RPC, id: String, restore: Bool, current: () -> Bool) async throws
    -> (page: HistoryPage, metadata: JSON?)? {
    if source.shared {
      // Get the active turn and history from one server snapshot. A second
      // list/read after subscribing could include deltas already in the queue.
      joining = []
      let reply = try await source.call("thread/resume", [
        "threadId": id, "excludeTurns": true,
        "initialTurnsPage": ["limit": 8, "sortDirection": "desc", "itemsView": "full"] as JSON,
      ])
      guard current() else { return nil }
      let thread = reply.obj("thread"), initial = reply.obj("initialTurnsPage")
      guard thread.str("id") == id, let turns = initial["data"] as? [JSON] else {
        throw Issue("共享服务未返回会话快照，请检查 Codex CLI 版本。")
      }
      var first = HistoryPage(Array(turns.reversed()))
      first.next = initial.str("nextCursor")
      let page = try await snapshot(source, id, initial: first)
      return (page, reply)
    }
    let page = try await snapshot(source, id)
    guard current() else { return nil }
    guard page.turnIDs.isEmpty, page.next.isEmpty, lines.isEmpty else { return (page, nil) }
    let metadata = try await source.call("thread/read", ["threadId": id, "includeTurns": false])
    guard current() else { return nil }
    let thread = metadata.obj("thread")
    try checkThread(thread, id: id)
    guard thread.str("historyMode") == "paginated", !thread.str("preview").isEmpty
    else { return (page, metadata) }
    historyReady = false
    guard restore else {
      link = .missingHistory
      throw Issue("本机历史索引未就绪。点「恢复历史」让 Codex 重新载入此会话，草稿会保留。")
    }
    var params = CodexMode.readOnly.threadParameters(cwd)
    params["threadId"] = id
    if !usesFullHistory { params["excludeTurns"] = true }
    let result = try await source.call("thread/resume", params)
    guard current() else { return nil }
    try checkThread(result.obj("thread"), id: id)
    let recovered = try await snapshot(source, id)
    guard current() else { return nil }
    guard !recovered.turnIDs.isEmpty || !recovered.next.isEmpty else {
      link = .missingHistory
      throw Issue("重新载入后仍未读到历史。草稿已保留，请稍后重试。")
    }
    attached = true
    return (recovered, result)
  }

  func open() async { await open(restoring: nil) }

  private func open(restoring requested: String?) async {
    #if DEBUG
      if sessionID == "ui-fixture" {
        ready = true
        return
      }
    #endif
    guard !requiresAccountConfirmation, !archiving, !ended, !opening, !ready, !running, !loadingOlder else { return }
    let source = rpc
    var joiningTurn: String?
    opening = true
    defer {
      joining = nil
      opening = false
      releaseUnavailable(source)
    }
    do {
      let account = meter?.account
      if codex && !sessionID.isEmpty {
        let id = sessionID
        try await RPC.waitForExit(of: id)
        guard !requiresAccountConfirmation, !ended, !archiving, source === rpc, sessionID == id else { return }
        guard account == meter?.account else { throw Issue("账号已切换，请核对后重新连接。") }
      }
      quotaAccount = account
      try await source.connect(engine, cwd: cwd)
      guard !ended, source === rpc else { return }
      if codex {
        guard account == meter?.account else { throw Issue("连接期间账号已切换。") }
        if !sessionID.isEmpty {
          let sid = sessionID
          let stamp = generation, ticket = submission, rev = revision
          func current() -> Bool {
            !Task.isCancelled && !ended && !running && !loadingOlder
              && account == meter?.account && sid == sessionID && source === rpc && generation == stamp
              && submission == ticket && revision == rev
          }
          guard let (page, metadata) = try await openingHistory(source, id: sid, restore: requested == sid,
            current: current), current() else { return }
          let prepared = await prepareHistory(page)
          guard current() else { return }
          guard applyHistory(page, prepared: prepared) else {
            throw Issue("最近记录暂不可用，已保留当前对话。")
          }
          historyReady = true
          let reply: JSON
          if let metadata { reply = metadata }
          else { reply = try await source.call("thread/read", ["threadId": sid, "includeTurns": false]) }
          guard !ended, sid == sessionID, source === rpc else { return }
          let thread = reply.obj("thread")
          if !source.shared { try checkThread(thread, id: sid) }
          readSettings(thread, reply: reply)
          if source.shared {
            attached = true
            if page.status == "inProgress" { joiningTurn = page.turnIDs.last }
            if thread.obj("status").str("type") == "active" && page.status != "inProgress" {
              throw Issue("共享服务未返回运行中的任务，请重新连接。")
            }
          } else if page.status == "inProgress" {
            link = .occupied
            throw Issue("会话仍在执行，请完成后重新连接。")
          }
          if !source.shared || page.status != "inProgress" { resolveInterruption(page) }
          let path = thread.str("path")
          if !path.isEmpty {
            usageTask = Task { [weak self] in
              let record = await Task.detached(priority: .utility) { HistoricUsage.latest(path) }
                .value
              guard let self, !self.ended, !self.running, self.tokenTotal == nil, let record else {
                return
              }
              self.contextUsed = record.used
              self.contextMax = record.limit
              self.tokenTotal = record.total
            }
          }
        }
        if sessionID.isEmpty {
          let cfg =
            (try? await source.call("config/read", ["cwd": cwd], timeout: 5))?.obj("config") ?? [:]
          if !manualModel { selected = cfg.str("model") }
          if !manualEffort { effort = cfg.str("model_reasoning_effort") }
          origin = "配置"
        }
        let rows =
          (try? await source.call("model/list", ["limit": 100], timeout: 8))?.rows("data") ?? []
        choices = rows.compactMap { row in
          let id = row.str("model")
          let levels = row.rows("supportedReasoningEfforts").map { $0.str("reasoningEffort") }
          let fast = row["serviceTiers"] == nil
            ? (row["additionalSpeedTiers"] as? [String])?.contains("fast") == true
            : row.rows("serviceTiers").contains { $0.str("id") == "priority" }
          return id.isEmpty
            ? nil
            : Choice(
              id: id, name: id, levels: levels,
              acceptsImages: (row["inputModalities"] as? [String])?.contains("image") ?? true,
              supportsFast: fast)
        }
      } else {
        var params: JSON = ["cwd": cwd, "mcpServers": [JSON]()]
        if !sessionID.isEmpty { params["sessionId"] = sessionID }
        let reply = try await source.call(sessionID.isEmpty ? "session/new" : "session/load", params)
        if sessionID.isEmpty { sessionID = reply.str("sessionId") }
        guard !sessionID.isEmpty else { throw Issue("没有返回会话 ID。") }
        flushText()
        config(reply)
        agyStream = ""
      }
      guard !ended, source === rpc, source.connected else { throw Issue("CLI 连接已中断。") }
      if codex && account != meter?.account { throw Issue("连接期间账号已切换。") }
      ready = true
      link = .normal
      if let queued = joining {
        joining = nil
        if let joiningTurn { adoptSharedTurn(joiningTurn) }
        replaySharedEvents(queued)
      }
      if attached { scheduleWriterRelease() }
      lastChecked = Date()
    } catch {
      guard !ended, !requiresAccountConfirmation, source === rpc else { return }
      ready = false
      if recovery == nil && link != .occupied && !needsHistoryRestore { link = .offline }
      if !(error is CancellationError) || self.error.isEmpty {
        self.error = error.localizedDescription
      }
    }
  }
  func config(_ reply: JSON) {
    if let opt = reply.rows("configOptions").first(where: {
      $0.str("category") == "model" || $0.str("id") == "model"
    }) {
      agyConfigKey = opt.str("id")
      choices = opt.rows("options").flatMap { $0["options"] == nil ? [$0] : $0.rows("options") }.map
      { Choice(id: $0.str("value"), name: $0.str("name")) }
      selected = opt.str("currentValue")
      appliedModel = selected
    } else if let models = reply["models"] as? JSON {
      choices = models.rows("availableModels").map {
        Choice(id: $0.str("modelId"), name: $0.str("name"))
      }
      selected = models.str("currentModelId")
      appliedModel = selected
    }
  }
  func hydrate(_ thread: JSON) throws {
    guard thread.str("id") == sessionID else { throw Issue("返回的会话与选择不一致。") }
    if let turns = thread["turns"] as? [JSON] { accept(HistoryPage(turns)) }
    if thread.obj("status").str("type") == "active"
      || thread.rows("turns").last?.str("status") == "inProgress"
    {
      throw Issue("该会话正在执行，请在原客户端完成后重新打开。")
    }
  }
  nonisolated static func line(
    _ item: JSON, turn: String, started: Bool = false, completed: Bool = false,
    prepared: WireUserMessage? = nil
  ) -> Line? {
    let type = item.str("type")
    let id = turn + "/" + item.str("id")
    switch type {
    case "agentMessage":
      return Line(id: id, kind: .agent, text: item.str("text"), suggestions: Line.SuggestedAnswer.read(item))
    case "userMessage":
      let message = prepared ?? WireUserMessage(item.rows("content"))
      return Line(id: id, kind: .user, text: message.text,
        photos: message.images.map { Attachment(data: $0) })
    case "collabAgentToolCall", "subAgentActivity":
      let (activity, text) = ToolActivity.collaboration(item, started: started)
      return Line(id: id, kind: .tool, text: text, label: "子代理", activity: activity)
    case "reasoning", "hookPrompt": return nil
    default: break
    }
    var activity = ToolActivity.codex(item, started: started)
    if type == "imageGeneration", activity.state == .done {
      let path = item.str("savedPath")
      var photos = [Attachment]()
      if !path.isEmpty {
        activity.paths = [path]
      } else {
        let result = item.str("result")
        if !result.isEmpty, result.utf8.count < 42_666_666,
          let data = Data(base64Encoded: result) {
          photos = [Attachment(data: data)]
        }
      }
      return Line(id: id, kind: .tool, text: "", label: type, photos: photos, activity: activity)
    }
    var label = type
    var text = ""
    switch type {
    case "commandExecution":
      let header = item.str("command") + "\n"
      let output = item["aggregatedOutput"] as? String
      let status = item.str("status")
      // A command can finish before its turn, or still be marked active
      // in an interrupted turn. Missing status alone is not confirmation.
      let terminal = activity.state == .done || activity.state == .failed || activity.state == .declined
      let closed = activity.state != .active && (completed || (!started && !status.isEmpty && terminal))
      let source: Line.CommandOutput = output == nil
        ? (closed ? .completeOmitted : .omitted) : (closed ? .complete : .partial)
      return Line(id: id, kind: .tool, commandOutput: source,
        commandHeaderBytes: UInt32(exactly: header.utf8.count) ?? 0,
        text: header + (output ?? ""), label: "终端 · " + status, activity: activity)
    case "fileChange":
      label = "文件变更 · " + item.str("status")
      text = item.rows("changes").map { $0.str("path") + "\n" + $0.str("diff") }.joined(
        separator: "\n")
    case "imageView":
      label = "查看图片"
      text = item.str("path")
    case "mcpToolCall", "dynamicToolCall":
      label = type == "mcpToolCall" ? "MCP 工具" : "动态工具"
      // An active MCP row holds only the latest progress message. Its
      // service and tool are already in the searchable activity title.
      text = activity.external == .mcp && activity.state == .active
        ? "" : ToolActivity.externalText(item)
    case "webSearch":
      label = activity.webAction?.label ?? "网页搜索"
      text = activity.title
    case "enteredReviewMode", "exitedReviewMode":
      // The server supplies a user-facing target or report. Review
      // boundaries are neither assistant replies nor turn outcomes.
      label = activity.title
      text = item.str("review")
    case "plan":
      label = "执行计划"
      text = item.str("text")
    default:
      text = [item.str("tool"), item.str("name"), item.str("query"), item.str("status")].filter {
        !$0.isEmpty
      }.joined(separator: " · ")
      if !item.str("output").isEmpty { text += "\n" + item.str("output") }
      if !item.obj("error").str("message").isEmpty {
        text += "\n" + item.obj("error").str("message")
      }
    }
    return Line(id: id, kind: .tool, text: text, label: label, activity: activity)
  }

  func upsert(_ row: Line) {
    upsert(row, at: lines.lastIndex(where: { $0.id == row.id }))
  }
  private func upsert(_ row: Line, at index: Int?) {
    if let i = index {
      if row.kind == .agent, lines[i].kind == .agent,
        SourceText.identical(row.id, lines[i].id), row.photos.isEmpty, lines[i].photos.isEmpty,
        row.activity == nil, lines[i].activity == nil, row.label.isEmpty, lines[i].label.isEmpty,
        row.suggestions == lines[i].suggestions {
        if i == lines.count - 1 {
          nextEdit = .revisedReply
        } else {
          // Keep the structural notification. Only the projection knows
          // whether this earlier reply still occupies the same rows.
          firstOutput = i
        }
      } else if row.kind == .tool {
        // Only a confirmed active -> terminal transition of the very
        // same command can use the output window. A later correction,
        // a new command, or a missing identity still breaks that window.
        if row.commandOutput.finished, row.activity?.kind == .shell,
          let state = row.activity?.state, state == .done || state == .failed || state == .declined,
          lines[i].kind == .tool, lines[i].activity?.kind == .shell,
          lines[i].activity?.state == .active, !lines[i].commandOutput.finished,
          lines[i].photos.isEmpty, row.photos.isEmpty, row.sameCommand(as: lines[i]) {
          firstOutput = i
        }
        let answer = lines.last?.kind == .agent
        let end = lines.count - (answer ? 1 : 0)
        if i < end && lines[i..<end].allSatisfy({ $0.kind == .tool }) {
          nextEdit = answer ? .toolsAndReply : .toolSuffix
        }
      }
      identifiedEdit = verifiedUniqueRows && SourceText.identical(row.id, lines[i].id)
      lines[i] = row
    } else {
      if row.kind == .tool { nextEdit = .toolSuffix }
      if row.kind == .agent { nextEdit = .newReply }
      includeRowID(row, checked: true)
      lines.append(row)
    }
  }
  // Several supplements can echo before the question, or in its place.
  // Count only those that could pass for it, without keeping their payloads.
  private struct PromptSteers {
    var sent = false
    var matching = 0
    var matchingImages = false
  }
  private var promptSteers = PromptSteers()

  private func possibleEchoes(after index: Int, turn: String, excluding id: String? = nil) -> [Int] {
    let original = lines[index].text
    return ((index + 1)..<lines.endIndex).filter {
      lines[$0].kind == .user && lines[$0].id != id && lines[$0].id.hasPrefix(turn + "/")
        && lines[$0].text.trimmingCharacters(in: .whitespacesAndNewlines) == original
    }
  }

  private func confirmsPrompt(_ row: inout Line, at index: Int) -> Bool {
    guard promptSteers.sent else { return true }
    let existing = ((index + 1)..<lines.endIndex).first { lines[$0].kind == .user && lines[$0].id == row.id }
    let original = lines[index].text
    // A picture is no longer proof that this is the initial question.
    // A pure-image steer and a pure-image question even share the same empty text.
    if row.photos.isEmpty || !row.photos.elementsEqual(lines[index].photos, by: { $0.data == $1.data }) {
      if promptSteers.matching > 0 {
        guard row.text.trimmingCharacters(in: .whitespacesAndNewlines) == original else { return false }
        let others = possibleEchoes(after: index, turn: activeTurn, excluding: row.id)
        guard others.count >= promptSteers.matching else { return false }
        // Either item can acquire its images only on completion.
        guard (lines[index].photos.isEmpty && !promptSteers.matchingImages) || (finalized.contains(row.id)
          && others.allSatisfy({ finalized.contains(lines[$0].id) })) else { return false }
        // Only a text-only echo may inherit the question's missing images.
        if let first = others.first(where: { lines[$0].photos.isEmpty && SourceText.identical(lines[$0].text, original) }),
          !row.photos.isEmpty || first < (existing ?? lines.endIndex) || !SourceText.identical(row.text, original) {
          if let existing { lines[existing] = row } else { lines.append(row) }
          row = lines.remove(at: first)
          return true
        }
      }
      guard row.photos.isEmpty && SourceText.identical(row.text, original) else { return false }
    } else if !SourceText.identical(row.text, original) {
      return false
    }
    if let existing { lines.remove(at: existing) }
    return true
  }

  // An explicit rejection or a timeout before the writer claimed the
  // request rules out this supplement, even after the turn has finished.
  private func rejectSteer(_ local: String, turn: String, previous: PromptSteers) {
    guard !ended, let receipt = promptReceipt, receipt.local == local else { return }
    if promptID == local { promptSteers = previous }
    let key = receipt.surrogate ?? local
    guard let i = lines.lastIndex(where: { $0.id == key && $0.kind == .user }) else { return }
    let later = possibleEchoes(after: i, turn: turn)
    if previous.matching > 0, promptID == local, !lines[i].photos.isEmpty || previous.matchingImages,
      later.contains(where: { !finalized.contains(lines[$0].id) }) { return }
    guard later.count > previous.matching,
      let j = later.first(where: { lines[$0].photos.isEmpty && SourceText.identical(lines[$0].text, lines[i].text) })
    else { return }
    let id = lines.remove(at: j).id
    promptReceipt?.echo = (id, revision &+ 1, false)
    lines[i].id = id
    if promptID == local { promptID = "" }
  }

  // Both protocols feed the same text accumulator and terminal-state handler.
  private func receive(_ event: AgentEvent, completedTurn: String = "") {
    guard !ended else { return }
    switch event {
    case .item(var row, let final):
      let repeated = finalized.contains(row.id)
      if repeated {
        // A second explicit command result can correct an earlier one.
        // Never reopen the stream for starts, deltas or missing output.
        guard final, row.commandOutput == .complete, let state = row.activity?.state,
          state == .done || state == .failed || state == .declined else { return }
      }
      flushText()
      if final && !repeated { finalized.insert(row.id) }
      if row.kind == .user, !promptID.isEmpty, let i = lines.lastIndex(where: { $0.id == promptID }),
        lines[i].kind == .user, confirmsPrompt(&row, at: i) {
        row.reconcileImages(with: lines[i])
        if row.text.isEmpty { row.text = lines[i].text }
        promptReceipt?.confirm(promptID, as: row.id, revision: revision &+ 1)
        // Only an immediately echoed local prompt is known to own its
        // entire provisional key. After any other edit, keep the superset.
        if let receipt = promptReceipt, receipt.index == i, receipt.base &+ 1 == revision,
          SourceText.identical(receipt.local, lines[i].id) {
          loadedTurns?.remove(lines[i].turnKey)
        }
        includeRowID(row, checked: false)
        lines[i] = row
        promptID = ""
      } else {
        let index = lines.lastIndex(where: { $0.id == row.id })
        if repeated {
          guard let index, lines[index].commandOutput.finished,
            row.sameCommand(as: lines[index]) else { return }
        }
        if let index {
          let old = lines[index]
          row.reconcileImages(with: old,
            unique: verifiedUniqueRows || !lines[..<index].contains { $0.id == old.id })
          row.reconcileText(with: old, final: final)
          // The accumulator may already contain the entire reply. Keep the
          // finalization barrier above without invalidating its append range.
          // A started/completed pair can repeat the same server echo.
          // Finalization above still closes its event stream. Retain the
          // exact append boundary only when all source and attachment IDs agree.
          if row.kind == .user, promptReceipt?.echo?.id == row.id,
            SourceText.identical(old.id, row.id), old.photos.elementsEqual(row.photos, by: { $0.id == $1.id }),
            old.sameContent(as: row) { return }
          let reply = final && row.kind == .agent && SourceText.identical(old.id, row.id)
          if (!final || repeated || reply), row.photos.isEmpty, old.sameContent(as: row) { return }
        }
        if let index {
          if row.kind == .agent && lines[index].text.isEmpty { noteSharedArrival(row) }
        } else {
          noteSharedArrival(row)
        }
        upsert(row, at: index)
      }
    case .delta(let key, let kind, let text, let command):
      guard !finalized.contains(key), !text.isEmpty else { return }
      // Interleaved stdout usually targets one of the newest tools. Walk
      // from the tail just like flushText, including for non-last commands.
      if let index = lines.lastIndex(where: { $0.id == key }) {
        if kind == .agent, lines[index].kind == .agent, lines[index].text.isEmpty,
          pendingText[key] == nil {
          noteSharedArrival(Line(id: key, kind: kind, text: text))
        }
        enqueue(text, for: key)
      } else {
        var row = Line(id: key, kind: kind, commandOutput: command ? .fragment : .none,
          text: text, label: kind == .tool ? "执行中" : "")
        noteSharedArrival(row)
        if kind == .agent, pendingText.isEmpty, let cut = burstCut(text) {
          enqueue(String(text[cut...]), for: key)
          row.text = String(text[..<cut])
        }
        upsert(row, at: nil)
      }
    case .finished(let result):
      flushText()
      guard running else { return }
      // Only a live completion can use receipt time. Reopening history
      // must never stamp old replies with the time the tab was opened.
      if result.terminal {
        if !activeTurn.isEmpty {
          completionTimes[activeTurn] = result.completedAt ?? .now
        } else if !codex, let last = lines.last, last.kind == .agent {
          completionTimes[last.id] = .now
        }
      }
      if !activeTurn.isEmpty {
        lastTurnID = activeTurn
        if rpc.shared && !requiresAccountConfirmation { sharedAnchor = activeTurn }
        retiredTurns.insert(activeTurn)
        if !promptID.isEmpty, let i = lines.lastIndex(where: { $0.id == promptID }) {
          promptReceipt?.confirm(promptID, as: activeTurn + "/pending", revision: revision &+ 1, synthetic: true)
          lines[i].id = activeTurn + "/pending"
        }
      }
      lastChecked = Date()
      lastStatus = result.status
      error = result.message
      let maintenance = automaticCompaction
      // A generic finish, a stop racing a success or an unscoped event
      // cannot confirm the patch or authorize another write.
      let completed = result.status == "completed" && !stopping
        && !completedTurn.isEmpty && SourceText.identical(completedTurn, activeTurn)
      if !maintenance {
        if completed && !requiresAccountConfirmation && quotaAccount == meter?.account {
          turnDiff.complete(completedTurn)
        } else {
          turnDiff.begin()
        }
      }
      let advance = !queuedMessages.isEmpty && completed && canContinueQueue
      clearTurn(advanceQueue: advance)
      if !maintenance { changed?(result.label) }
    case .disconnected(let reason):
      pauseQueue()
      flushText()
      syncing?.cancel()
      generation &+= 1
      ready = false
      attached = false
      link = .offline
      error = reason
      if running {
        if sent || !activeTurn.isEmpty {
          uncertainTurn = activeTurn
          if !activeTurn.isEmpty { retiredTurns.insert(activeTurn) }
          lastStatus = "unknown"
          error += " 任务没有自动重发。"
          if !promptID.isEmpty, let i = lines.lastIndex(where: { $0.id == promptID }) {
            if activeTurn.isEmpty {
              lines.remove(at: i)
              restorePrompt()
            } else {
              promptReceipt?.confirm(promptID, as: activeTurn + "/pending", revision: revision &+ 1, synthetic: true)
              lines[i].id = activeTurn + "/pending"
            }
          }
          // The queue entry owns its original text independently of the transcript.
          if activeTurn.isEmpty && pendingQueued != nil { restorePrompt() }
          clearTurn()
          changed?("结果待确认")
        } else {
          endUnsent()
        }
      }
      if codex { scheduleRecovery() } else { error += " 请关闭该标签并重新打开会话。" }
    }
  }

  // A queue is private to one attached writer. A shared daemon has no
  // atomic "start only if still idle" operation, so every write there
  // also requires a fresh user action and an idle check.
  struct QueuedMessage: Identifiable {
    let id = UUID()
    let text: String
    fileprivate let thread: String, source: ObjectIdentifier, account: Int?
    fileprivate let shared: Bool
    fileprivate let project: String?
    fileprivate let mode: CodexMode, model: String, effort: String
  }
  static let queueLimit = 3
  @Published private(set) var queuedMessages = [QueuedMessage]()
  @Published private(set) var queuePaused = false
  @Published private(set) var checkingQueue = false
  private var pendingQueued: QueuedMessage?
  private var turnProject: String?
  // After a shared write, the next notification could belong to the
  // phone. Only our turn/start reply identifies the owner of this text.
  private var awaitingSharedStart: [SharedEvent]?

  private var queueAvailable: Bool {
    #if canImport(AppKit)
      if let workspace, workspace.chat !== self || workspace.workspaceSuspended { return false }
    #endif
    return codex && ready && attached && rpc.connected && !ended && !stopping
      && !requiresAccountConfirmation && quotaAccount == meter?.account && !archiving
      && link == .normal && !changingConnection && !automaticCompaction && !sessionID.isEmpty
      && uncertainTurn == nil && requests.isEmpty && supplements.isEmpty && supplementNotice.isEmpty
      && !queuePaused
  }
  private var canContinueQueue: Bool {
    running && (rpc.shared || (sent && pendingUser != nil)) && !activeTurn.isEmpty && queueAvailable
  }
  var canQueue: Bool {
    canContinueQueue && queuedMessages.count < Self.queueLimit && !importingImages && photos.isEmpty
      && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }
  private func matchesQueue(_ message: QueuedMessage) -> Bool {
    queueAvailable && message.source == ObjectIdentifier(rpc) && message.shared == rpc.shared
      && SourceText.identical(message.thread, sessionID) && message.account == quotaAccount
      && message.mode == mode && message.model == selected && message.effort == effort
  }
  // Keep disk and defaults reads out of SwiftUI's button state and typing.
  private func mayDispatch(_ message: QueuedMessage) -> Bool {
    guard matchesQueue(message), let key = message.project, ProjectMode.key(cwd) == key else { return false }
    return ProjectMode.saved(key, session: message.thread) == message.mode
  }
  func enqueueDraft(after turn: String) {
    guard canQueue, SourceText.identical(activeTurn, turn) else { return }
    let message = QueuedMessage(text: draft, thread: sessionID, source: ObjectIdentifier(rpc),
      account: quotaAccount, shared: rpc.shared, project: turnProject, mode: mode, model: selected, effort: effort)
    queuedMessages.append(message)
    if !mayDispatch(message) { pauseQueue() }
    draft = ""
    workspace?.scheduleSave()
  }
  func pauseQueue() {
    let withdrawn = withdrawQueuedWrite()
    if !queuePaused && (withdrawn || !queuedMessages.isEmpty || (pendingQueued != nil && !sent)) {
      queuePaused = true
    }
  }
  private func withdrawQueuedWrite() -> Bool {
    pendingQueued != nil && sent && activeTurn.isEmpty && rpc.withdrawQueuedPrompt()
  }
  @discardableResult func withdrawQueued(_ id: UUID) -> String? {
    guard !ended, let index = queuedMessages.firstIndex(where: { $0.id == id }) else { return nil }
    let message = queuedMessages.remove(at: index)
    if queuedMessages.isEmpty && (pendingQueued == nil || sent) { queuePaused = false }
    workspace?.scheduleSave()
    return message.text
  }

  var canConfirmQueued: Bool {
    guard let next = queuedMessages.first else { return false }
    return next.shared && !checkingQueue && !running && lastStatus == "completed" && matchesQueue(next)
  }
  func confirmQueued(_ id: UUID) async {
    guard canConfirmQueued, let next = queuedMessages.first, next.id == id else { return }
    let source = rpc, ticket = submission
    checkingQueue = true
    defer { checkingQueue = false }
    let thread = try? await source.call("thread/read", ["threadId": next.thread, "includeTurns": false],
      timeout: 5).obj("thread")
    guard queuedMessages.first?.id == id, !ended else { return }
    guard !Task.isCancelled, ticket == submission, !running, mayDispatch(next),
      let thread, SourceText.identical(thread.str("id"), next.thread),
      SourceText.identical(thread.str("cwd"), cwd),
      thread.obj("status").str("type") == "idle" else {
      pauseQueue()
      return
    }
    queuedMessages.removeFirst()
    submitPrompt(next.text, [], queued: next)
  }

  // The optimistic prompt can still be queued behind another request,
  // or halfway through writing an image. A live turn ID confirms receipt.
  var workspaceDraft: (text: String, photos: [Attachment]) {
    var snapshot = (text: draft, photos: photos)
    // Restore queued text as an ordinary draft. A workspace never carries
    // permission to dispatch on launch or after a connection is replaced.
    if !queuedMessages.isEmpty {
      snapshot.text = (queuedMessages.map(\.text) + [snapshot.text]).filter { !$0.isEmpty }
        .joined(separator: "\n")
    }
    if running, !sent || (activeTurn.isEmpty && (pendingQueued != nil || rpc.hasUnwrittenPrompt)),
      let user = pendingUser {
      snapshot.text = [pendingDraft, snapshot.text].filter { !$0.isEmpty }.joined(separator: "\n")
      snapshot.photos = user.photos + snapshot.photos
    }
    if !supplements.isEmpty {
      snapshot.text = (supplements.map(\.text) + [snapshot.text]).filter { !$0.isEmpty }
        .joined(separator: "\n")
      snapshot.photos = supplements.flatMap(\.photos) + snapshot.photos
    }
    return snapshot
  }

  // A turn can finish before the reply to turn/steer. Keep each original
  // until its own acknowledgement, independently of the visible timeline.
  private struct Supplement {
    let ticket: Int
    let text: String
    let photos: [Attachment]
    var failed = false
  }
  @Published private var supplements = [Supplement]()
  @Published private(set) var supplementNotice = ""
  // Redo can follow a failed upload. Only an unconfirmed prompt or a
  // supplement can return its original photo IDs to the editor.
  var pendingPhotoIDs: [UUID] {
    var ids = supplements.flatMap { $0.photos.map(\.id) }
    if activeTurn.isEmpty, let pendingUser { ids += pendingUser.photos.map(\.id) }
    return ids
  }
  var hasDraft: Bool {
    importingImages || !draft.isEmpty || !photos.isEmpty || !supplements.isEmpty || !queuedMessages.isEmpty
  }
  var awaitingSupplement: Bool { supplements.contains { !$0.failed } }
  var canSupplement: Bool {
    codex && !automaticCompaction && !requiresAccountConfirmation && running && !stopping && !ended
      && ready && !importingImages && !activeTurn.isEmpty && !sessionID.isEmpty
      && !supplements.contains { $0.ticket == submission } && hasMessageContent
      && (photos.isEmpty || choice?.acceptsImages != false)
  }

  func supplement() {
    guard canSupplement else { return }
    let turn = activeTurn, thread = sessionID, source = rpc, text = draft, pics = photos, ticket = submission
    let local = promptID, previous = promptSteers
    let matching = !local.isEmpty && pendingUser?.text == text.trimmingCharacters(in: .whitespacesAndNewlines)
    supplements.append(Supplement(ticket: ticket, text: text, photos: pics))
    if !pics.isEmpty { photos = [] }
    draft = ""
    Task {
      @MainActor func checkTurn() throws {
        guard !requiresAccountConfirmation, !ended, ready, running, !stopping, ticket == submission,
          pics.isEmpty || choice?.acceptsImages != false,
          turn == activeTurn, thread == sessionID, rpc === source else { throw CancellationError() }
      }
      do {
        try checkTurn()
        let response = try await source.call("turn/steer", timeout: 15, prepare: {
          ["threadId": thread, "expectedTurnId": turn, "input": Self.payload(text, pics, codex: true)]
        }, willSend: {
          try checkTurn()
          if !promptID.isEmpty {
            promptSteers.sent = true
            if matching {
              promptSteers.matching += 1
              if !pics.isEmpty { promptSteers.matchingImages = true }
            }
          }
        })
        settleSupplement(ticket, accepted: response.str("turnId") == turn)
      } catch {
        let timeout = error as? RPCTimeout
        if !local.isEmpty, error is Issue || (timeout?.method == "turn/steer" && timeout?.unsent == true) {
          rejectSteer(local, turn: turn, previous: previous)
        }
        settleSupplement(ticket, accepted: false)
      }
    }
  }

  private func settleSupplement(_ ticket: Int, accepted: Bool) {
    guard !ended, let index = supplements.firstIndex(where: { $0.ticket == ticket }) else { return }
    if accepted { supplements.remove(at: index) }
    else { supplements[index].failed = true }
    restoreFailedSupplements()
    // A successful receipt can change the saved draft without changing
    // anything currently in the editor.
    workspace?.scheduleSave()
  }

  private func restoreFailedSupplements() {
    // A newer prompt can still return to the draft. Keep the earlier
    // supplement in workspaceDraft until that prompt starts or rolls back.
    guard supplements.last?.failed == true, pendingUser == nil || !activeTurn.isEmpty else { return }
    // Prepend failures from newest to oldest even if replies arrive out
    // of order. Never replace the current turn's error or recovery status.
    let first = supplements.lastIndex(where: { !$0.failed }).map { $0 + 1 } ?? 0
    let recovered = supplements[first...]
    supplements.removeSubrange(first...)
    draft = (recovered.map(\.text) + [draft]).filter { !$0.isEmpty }.joined(separator: "\n")
    let attachments = recovered.flatMap(\.photos)
    if !attachments.isEmpty { photos = attachments + photos }
    supplementNotice = "补充消息未获确认，已放回草稿。请核对会话记录后再发送。"
  }

  private func restorePrompt() {
    guard let user = pendingUser else { return }
    if let pendingQueued {
      queuedMessages.insert(pendingQueued, at: 0)
      self.pendingQueued = nil
      pauseQueue()
      workspace?.scheduleSave()
      return
    }
    draft = [pendingDraft, draft].filter { !$0.isEmpty }.joined(separator: "\n")
    photos = user.photos + photos
  }

  private func endUnsent() {
    restorePrompt()
    lastStatus = uncertainTurn == nil ? "" : "unknown"
    clearTurn()
    changed?(uncertainTurn == nil ? "消息未发送" : "结果待确认")
  }

  private func clearTurn(advanceQueue: Bool = false) {
    if !advanceQueue { pauseQueue() }
    submission &+= 1
    stopDeadline?.cancel()
    stopDeadline = nil
    interruptSent = false
    activeTurn = ""
    agyStream = ""
    running = false
    automaticCompaction = false
    stopping = false
    sent = false
    pendingUser = nil
    pendingQueued = nil
    awaitingSharedStart = nil
    turnProject = nil
    pendingDraft = ""
    requests = []
    promptID = ""
    promptSteers = PromptSteers()
    restoreFailedSupplements()
    if requiresAccountConfirmation { invalidateLogin() } else { scheduleWriterRelease() }
    finalized.removeAll(keepingCapacity: true)
    if advanceQueue, let next = queuedMessages.first {
      guard mayDispatch(next) else { pauseQueue(); return }
      guard !next.shared else { return }
      queuedMessages.removeFirst()
      submitPrompt(next.text, [], queued: next)
    }
  }

  func submit() {
    guard canSend else { return }
    guard photos.isEmpty || (codex ? choice?.acceptsImages != false : rpc.images) else {
      error = "当前模型或引擎未声明支持图片，请切换模型或移除图片。"
      return
    }
    submitPrompt(draft, photos)
  }

  private func submitPrompt(_ text: String, _ pics: [Attachment], queued: QueuedMessage? = nil) {
    clearSharedArrival()
    let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let requestedModel = selected, access = mode, options = selectedOverrides
    let user = Line(kind: .user, text: question, photos: pics)
    syncing?.cancel()
    submission &+= 1
    let ticket = submission
    pendingUser = user
    pendingDraft = text
    pendingQueued = queued
    turnProject = codex ? queued?.project ?? ProjectMode.key(cwd) : nil
    sent = false
    lastStatus = ""
    if queued == nil {
      photos = []
      draft = ""
    }
    running = true
    error = ""
    stopping = false
    activeTurn = ""
    agyStream = ""
    Task { [self] in
      guard !ended, running, submission == ticket else { return }
      guard !requiresAccountConfirmation else { endUnsent(); return }
      if let queued, !matchesQueue(queued) { endUnsent(); return }
      let previousInterruption = uncertainTurn
      let previousReceipt = promptReceipt
      do {
        if codex && !attached {
          var params = access.threadParameters(cwd)
          let fresh = sessionID.isEmpty
          if !fresh {
            params["threadId"] = sessionID
            if !usesFullHistory { params["excludeTurns"] = true }
          }
          let source = rpc
          let reply = try await source.call(fresh ? "thread/start" : "thread/resume", params)
          guard !ended, running, submission == ticket, source === rpc else { return }
          guard !requiresAccountConfirmation else { endUnsent(); return }
          let thread = reply.obj("thread")
          if fresh { sessionID = thread.str("id") }
          guard !sessionID.isEmpty else { throw Issue("无法创建会话。") }
          guard thread.str("id") == sessionID else { throw Issue("会话信息不匹配。") }
          if thread.obj("status").str("type") == "active" {
            ready = false
            link = .occupied
            error = "会话仍在执行，消息未发送。请完成后重新连接。"
            endUnsent()
            releaseUnavailable(source)
            return
          }
          readSettings(thread, reply: reply)
          if fresh || !thread.rows("turns").isEmpty { try hydrate(thread) }
          attached = true
        }
        if !codex && !requestedModel.isEmpty && requestedModel != appliedModel {
          // Cancelling the prompt cannot undo an ACP change in flight.
          // Only a successful reply for this submission confirms the model.
          appliedModel = ""
          if agyConfigKey.isEmpty {
            _ = try await rpc.call(
              "session/set_model", ["sessionId": sessionID, "modelId": requestedModel])
          } else {
            _ = try await rpc.call(
              "session/set_config_option",
              ["sessionId": sessionID, "configId": agyConfigKey, "value": requestedModel])
          }
        }
        guard !ended, running, submission == ticket else { return }
        if !codex { appliedModel = requestedModel }
        let source = rpc, sid = sessionID
        let response = try await source.call(codex ? "turn/start" : "session/prompt",
          timeout: codex ? 45 : 0,
          prepare: { [codex, cwd] in
            let input = Self.payload(question, pics, codex: codex)
            guard codex else { return ["sessionId": sid, "prompt": input] }
            var p: JSON = ["threadId": sid, "input": input]
            p.merge(access.turnParameters(cwd)) { _, new in new }
            p.merge(options) { _, new in new }
            return p
          }, willSend: {
            // While encoding attachments, Stop and workspace autosave
            // must still see an unsent draft. Don't reuse a changed mode.
            guard !requiresAccountConfirmation, !ended, running, submission == ticket, source === rpc, sid == sessionID
            else { throw CancellationError() }
            if let queued, !mayDispatch(queued) { throw Issue("排队已暂停，消息未发送。") }
            guard !codex || mode == access else { throw Issue("访问模式已更改，请确认后重新发送。") }
            guard options["serviceTierForTurn"] == speedOverride,
              speedOverride == nil || (requestedModel == selected && choice?.supportsFast == true
                && quotaAccount == meter?.account)
            else { throw Issue("模型或速度已更改，请确认后重新发送。") }
            if lines.isEmpty { title = question.isEmpty ? "图片" : String(question.prefix(42)) }
            uncertainTurn = nil
            sent = true
            if queued?.shared == true { awaitingSharedStart = [] }
            workspace?.scheduleSave()
            promptID = user.id
            promptReceipt = PromptReceipt(local: user.id, index: lines.count, base: revision)
            includeRowID(user, checked: false)
            lines.append(user)
          }, didWrite: { [weak self, weak source] in
            guard let self, !self.ended, self.running, self.submission == ticket, self.rpc === source,
              self.pendingQueued == nil else { return }
            self.workspace?.scheduleSave()
          }, withdrawablePrompt: queued != nil)
        if codex {
          if !ended, running, submission == ticket {
            let start = response.obj("turn")
            let id = start.str("id")
            if queued != nil, id.isEmpty || retiredTurns.contains(id) {
              // A scoped event may already have confirmed a private write.
              guard activeTurn.isEmpty else { return }
              receive(.disconnected("未能确认排队消息的任务编号。"))
              source.close()
              return
            }
            if !id.isEmpty {
              guard !retiredTurns.contains(id), activeTurn.isEmpty || activeTurn == id else { return }
              activeTurn = id
            }
            if let buffered = awaitingSharedStart {
              awaitingSharedStart = nil
              replaySharedEvents(buffered)
              guard !ended, running, submission == ticket else { return }
            }
            if ["failed", "completed", "interrupted"].contains(start.str("status")) {
              receive(.finished(.codex(start)), completedTurn: id)
            } else if stopping {
              interruptIfReady()
            }
          }
        } else {
          guard !ended, running, submission == ticket else { return }
          receive(.finished(.acp(response.str("stopReason"))))
        }
      } catch {
        if !ended, running, submission == ticket {
          let timeout = error as? RPCTimeout
          if let queued, !queued.shared, !rpc.shared, ready, attached, rpc.connected,
            queued.source == ObjectIdentifier(rpc), SourceText.identical(queued.thread, sessionID),
            sent, !activeTurn.isEmpty,
            error is Issue || (timeout?.method == "turn/start" && timeout?.unsent == false) {
            // The private writer already confirmed this turn in a scoped event.
            return
          }
          // A rejected start and a timeout before writing both leave
          // the prior turn intact. An observed turn ID takes precedence.
          if codex, sent, activeTurn.isEmpty,
            error is Issue || (timeout?.method == "turn/start" && timeout?.unsent == true) {
            sent = false
            uncertainTurn = previousInterruption
            promptReceipt = previousReceipt
            if !promptID.isEmpty, let i = lines.lastIndex(where: { $0.id == promptID }) {
              lines.remove(at: i)
            }
            promptID = ""
          }
          if codex && (timeout != nil || (sent && !activeTurn.isEmpty)) {
            receive(.disconnected(sent ? "未收到发送确认。" : "连接会话超时，消息未发送。"))
            rpc.close()
            return
          }
          if queued != nil && !sent {
            // Rejection leaves the original subscription intact. Restore
            // our text before any phone turn can own the transcript.
            let buffered = awaitingSharedStart
            self.error = error.localizedDescription
            endUnsent()
            if let buffered, ready, attached { replaySharedEvents(buffered) }
            return
          }
          restorePrompt()
          if !promptID.isEmpty { lines.removeAll { $0.id == promptID } }
          if codex { attached = false }
          finish(error.localizedDescription)
        }
      }
    }
  }
  func stop() {
    guard !ended, running, !stopping else { return }
    pauseQueue()
    stopping = true
    for r in requests { respond(r, allow: false) }
    // No turn has been dispatched. Retire the submit ticket immediately
    // so a delayed resume cannot start a turn after the user cancelled.
    if waitingToSend {
      restorePrompt()
      finish()
      return
    }
    if codex {
      interruptIfReady()
    } else {
      rpc.send(["method": "session/cancel", "params": ["sessionId": sessionID]])
    }
    let ticket = submission
    stopDeadline = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(10)) } catch { return }
      guard let self, !Task.isCancelled, !self.ended, self.running, self.stopping,
        self.submission == ticket else { return }
      self.receive(.disconnected("未收到停止确认，已断开。"))
      self.rpc.close()
    }
  }
  // turn/started, a delta or the turn/start reply can supply the first
  // usable ID. Queue at most one interrupt regardless of their order.
  private func interruptIfReady() {
    guard stopping, !activeTurn.isEmpty, !interruptSent else { return }
    interruptSent = true
    let tid = activeTurn, sid = sessionID, source = rpc, ticket = submission
    Task { [weak self] in
      guard let self else { return }
      @MainActor func current() -> Bool {
        !self.ended && self.running && self.stopping && self.submission == ticket
          && self.rpc === source && self.sessionID == sid && self.activeTurn == tid
      }
      guard current() else { return }
      do {
        _ = try await source.call("turn/interrupt", ["threadId": sid, "turnId": tid], timeout: 8)
      } catch { if current() { self.error = error.localizedDescription } }
    }
  }
  func finish(_ reason: String = "") {
    let message = reason.isEmpty ? error : reason
    if waitingToSend && uncertainTurn != nil {
      let detail = [message, "消息未发送，上次任务的结果仍待确认。"].filter { !$0.isEmpty }
      receive(.finished(TurnResult(status: "unknown", message: detail.joined(separator: " "))))
      return
    }
    let status = stopping ? "interrupted" : message.isEmpty ? "completed" : "failed"
    receive(.finished(TurnResult(status: status, message: message)))
  }
  func close() {
    ended = true
    clearSharedArrival()
    idleWriter?.cancel()
    if !requests.isEmpty { requests = [] }
    turnPlan = nil
    turnDiff.reset()
    cancelImageImports()
    generation &+= 1
    stopDeadline?.cancel()
    stopDeadline = nil
    recovery?.cancel()
    syncing?.cancel()
    rpc.onLoss = nil
    rpc.onEvent = nil
    rpc.onUserMessage = nil
    #if TANDEM_RUST
      rpc.onDelta = nil
    #endif
    loadedTurns = nil
    activePage = nil
    flushClock.bind(nil)
    flushText()
    usageTask?.cancel()
    retireConnection()
  }
  private func acceptTurn(_ id: String, method: String) -> Bool {
    guard !waitingToSend else { return false }
    guard !id.isEmpty else { return true }
    guard !retiredTurns.contains(id), activeTurn.isEmpty || activeTurn == id else { return false }
    if activeTurn.isEmpty && (method.hasPrefix("item/") || method.hasPrefix("turn/")) {
      activeTurn = id
      if stopping && method != "turn/completed" { interruptIfReady() }
    }
    return true
  }
  private func receiveDelta(_ method: String, turn: String, item: String, text: String) {
    receive(.delta(id: turn + "/" + item,
      kind: method == "item/agentMessage/delta" ? .agent : .tool, text: text,
      command: method == "item/commandExecution/outputDelta"))
  }
  func event(_ method: String, _ p: JSON, _ requestID: Any?, prepared: WireUserMessage? = nil) {
    if method == "turn/started" || method == "turn/completed" || method == "turn/diff/updated" {
      // Check both IDs before a shared notification can claim the active turn.
      let inner = p.obj("turn").str("id"), outer = p.str("turnId")
      guard SourceText.identical(p.str("threadId"), sessionID),
        inner.isEmpty || outer.isEmpty || SourceText.identical(inner, outer) else { return }
    }
    if rpc.shared, !ended, !sessionID.isEmpty, p.str("threadId") == sessionID {
      if joining != nil {
        joining?.append((method, p, requestID, prepared))
        return
      }
      if method == "thread/settings/updated", requestID == nil, attached {
        let settings = p.obj("threadSettings")
        syncSharedDirectory(settings.str("cwd"))
        // An inherited model may have changed on the phone. Its successor
        // must not inherit a paid speed selection from this Mac.
        let model = settings.str("model")
        if !manualModel, !requiresAccountConfirmation, !model.isEmpty, !SourceText.identical(model, selected) {
          selected = model
        }
        return
      }
      // A scoped item can precede turn/started. It can veto an idle read,
      // but only the turn notification can take over an idle transcript.
      var busy = method == "thread/status/changed" && requestID == nil && p.obj("status").str("type") == "active"
      var started = ""
      if method == "turn/started" || method == "item/started" {
        let inner = p.obj("turn").str("id"), outer = p.str("turnId")
        guard requestID == nil, inner.isEmpty || outer.isEmpty || inner == outer else { return }
        if method == "turn/started" {
          guard !inner.isEmpty, !retiredTurns.contains(inner) else { return }
          started = inner
        } else {
          busy = !outer.isEmpty && !retiredTurns.contains(outer) && !p.obj("item").str("id").isEmpty
        }
      }
      if awaitingSharedStart != nil {
        // If the writer already claimed the packet, these events wait for the
        // receipt. Otherwise the phone can still prevent the queued write.
        if (busy || !started.isEmpty) && withdrawQueuedWrite() { queuePaused = true }
        awaitingSharedStart?.append((method, p, requestID, prepared))
        return
      }
      if busy, checkingQueue || (pendingQueued != nil && waitingToSend) {
        // Busy can arrive before turn/started, after the idle read was sent.
        pauseQueue()
        return
      }
      if !started.isEmpty, ready, attached {
        // The phone won the race between the idle read and the write.
        if pendingQueued != nil && waitingToSend { endUnsent() }
        if !running { adoptSharedTurn(started) }
      }
    }
    if let key = requestID {
      if rpc.shared && (!running || p.str("threadId") != sessionID) { return }
      approval(method, p, key)
      return
    }
    guard !ended else { return }
    if !codex {
      guard method == "session/update", sessionID.isEmpty || p.str("sessionId") == sessionID else {
        return
      }
      let u = p.obj("update")
      let type = u.str("sessionUpdate")
      let content = u.obj("content")
      switch type {
      case "user_message_chunk", "agent_message_chunk":
        let kind: Line.Kind = type == "user_message_chunk" ? .user : .agent
        if kind == .user && running { return }
        let text = content.str("type") == "text" ? content.str("text") : "[\(content.str("type"))]"
        if agyStream.isEmpty || lines.last?.id != agyStream || lines.last?.kind != kind {
          flushText()
          agyStream = UUID().uuidString
        }
        receive(.delta(id: agyStream, kind: kind, text: text))
      case "tool_call", "tool_call_update":
        flushText()
        let key = u.str("toolCallId")
        var row =
          lines.last(where: { $0.id == key }) ?? Line(id: key, kind: .tool, text: "", label: "工具调用")
        var activity = row.activity ?? ToolActivity(kind: .other, state: .active)
        activity.updateACP(u)
        row.activity = activity
        if !u.str("title").isEmpty { row.label = u.str("title") }
        let output = u.rows("content").map { $0.obj("content").str("text") }.joined(separator: "\n")
        if !output.isEmpty { row.text = output }
        if !u.str("status").isEmpty {
          row.label =
            (row.label.components(separatedBy: " · ").first ?? "工具") + " · " + u.str("status")
        }
        receive(.item(row, final: false))
      case "usage_update":
        contextUsed = u["used"] as? Int
        contextMax = u["size"] as? Int
      case "config_option_update": config(u)
      default: break
      }
      return
    }
    if method == "account/rateLimits/updated" || method == "account/updated" {
      if method == "account/updated", p.str("reason") != "workspaceRoutingReady" { pauseQueue() }
      // Other processes can outlive an external login. Keep their local
      // usage events, but don't repopulate or clear the new login's quota.
      guard let meter, quotaAccount == meter.account else { return }
      meter.receive(method, p)
      return
    }
    meter?.receive(method, p)
    if method == "thread/tokenUsage/updated", p.str("threadId") == sessionID {
      let turn = p.str("turnId")
      if running && !turn.isEmpty && !activeTurn.isEmpty && turn != activeTurn { return }
      usage(p)
      return
    }
    guard running, p.str("threadId") == sessionID else { return }
    if method == "item/mcpToolCall/progress" {
      // A progress report is neither a turn receipt nor a text delta. An
      // orphan must not acquire an ID or bring back a completed tool.
      let item = p.str("itemId")
      guard !sessionID.isEmpty, !activeTurn.isEmpty, !item.isEmpty,
        SourceText.identical(p.str("threadId"), sessionID),
        SourceText.identical(p.str("turnId"), activeTurn),
        let message = p["message"] as? String else { return }
      let key = activeTurn + "/" + item
      guard !finalized.contains(key),
        let i = lines.lastIndex(where: { SourceText.identical($0.id, key) }),
        lines[i].kind == .tool, lines[i].activity?.external == .mcp,
        lines[i].activity?.state == .active,
        !SourceText.identical(lines[i].text, message) else { return }
      var row = lines[i]
      row.text = message
      upsert(row, at: i)
      return
    }
    if method == "turn/plan/updated" || method == "turn/diff/updated" {
      // An unsolicited snapshot cannot confirm a pending turn or claim
      // the next prompt after a cancelled send.
      guard !sessionID.isEmpty, !activeTurn.isEmpty, p.str("turnId") == activeTurn else { return }
      if method == "turn/diff/updated" {
        // Empty is authoritative, including when the tracker is invalidated.
        guard !automaticCompaction, !requiresAccountConfirmation, quotaAccount == meter?.account,
          let text = p["diff"] as? String else { return }
        turnDiff.replace(text, for: p.str("turnId"))
      } else if let plan = TurnPlan(p) {
        updatePlan(plan.steps.isEmpty ? nil : plan)
      }
      return
    }
    let turn = p.obj("turn")
    if !turn.str("id").isEmpty, !p.str("turnId").isEmpty, turn.str("id") != p.str("turnId") { return }
    let tid = p.str("turnId").isEmpty ? turn.str("id") : p.str("turnId")
    // An event without a turn ID cannot replace or retire the queued prompt.
    if pendingQueued != nil, tid.isEmpty, method.hasPrefix("item/") || method.hasPrefix("turn/") { return }
    guard acceptTurn(tid, method: method) else { return }
    switch method {
    case "serverRequest/resolved":
      if let key = p["requestId"] { requests.removeAll { $0.matches(key) } }
    case "item/started", "item/completed":
      let completed = method == "item/completed"
      if let row = Self.line(p.obj("item"), turn: tid, started: !completed, completed: completed,
        prepared: prepared) {
        receive(.item(row, final: completed))
      }
    case "item/agentMessage/delta", "item/commandExecution/outputDelta", "item/plan/delta":
      receiveDelta(method, turn: tid, item: p.str("itemId"), text: p.str("delta"))
    case "turn/completed":
      guard tid.isEmpty || SourceText.identical(tid, activeTurn) else { return }
      if let ms = turn["durationMs"] as? Int { durations[tid] = max(1, ms / 1000) }
      receive(.finished(.codex(turn)), completedTurn: tid)
    case "error":
      if p["willRetry"] as? Bool != true {
        pauseQueue()
        error = p.obj("error").str("message")
      }
    default: break
    }
  }
  func approval(_ method: String, _ p: JSON, _ key: Any) {
    guard key is String || WireJSON.integerID(key) != nil else { return }
    var no: JSON = ["decision": "decline"]
    var yes: JSON? = ["decision": "accept"]
    var form: QuestionForm?
    var title = "请求执行命令"
    var detail = [p.str("cwd"), p.str("command"), p.str("reason")].filter { !$0.isEmpty }.joined(
      separator: "\n")
    switch method {
    case "item/tool/requestUserInput":
      no = ["answers": JSON()]
      yes = nil
      guard codex, !p.str("threadId").isEmpty, !p.str("turnId").isEmpty,
        let questions = QuestionForm(p) else {
        // A malformed replay retires its card, but must not establish a
        // turn ID while a newly dispatched prompt awaits its first receipt.
        if codex, p.str("threadId") == sessionID, !activeTurn.isEmpty, p.str("turnId") == activeTurn {
          requests.removeAll { $0.matches(key) }
        }
        rpc.send(["id": key, "result": no])
        return
      }
      form = questions
      title = "等待回答"
    case "item/commandExecution/requestApproval": if p.str("command").isEmpty { yes = nil }
    case "item/fileChange/requestApproval":
      title = "请求修改文件"
      if !p.str("grantRoot").isEmpty {
        title = "请求目录写入权限（可能持续到会话结束）"
        detail += "\n" + p.str("grantRoot")
      }
      let turn = p.str("turnId").isEmpty ? activeTurn : p.str("turnId")
      let item = p.str("itemId")
      if !turn.isEmpty, !item.isEmpty {
        let id = turn + "/" + item
        if let row = lines.last(where: { $0.activity?.kind == .edit && SourceText.identical($0.id, id) }) {
          detail += "\n" + row.text
        }
      }
    case "item/permissions/requestApproval":
      title = "请求本轮额外权限"
      let permissions = p.obj("permissions")
      detail +=
        "\n"
        + String(
          decoding: (try? JSONSerialization.data(
            withJSONObject: permissions, options: .prettyPrinted)) ?? Data(), as: UTF8.self)
      yes = ["permissions": permissions, "scope": "turn"]
      no = ["permissions": JSON(), "scope": "turn"]
    case "session/request_permission":
      title = "Antigravity 请求权限"
      let tool = p.obj("toolCall")
      detail = tool.str("title")
      if let raw = tool["rawInput"], JSONSerialization.isValidJSONObject(raw),
        let data = try? JSONSerialization.data(withJSONObject: raw, options: .prettyPrinted)
      {
        detail += "\n" + String(decoding: data, as: UTF8.self)
      }
      no = ["outcome": ["outcome": "cancelled"]]
      yes = nil
      if let once = p.rows("options").first(where: { $0.str("kind") == "allow_once" }) {
        yes = ["outcome": ["outcome": "selected", "optionId": once.str("optionId")]]
      }
    default:
      rpc.send(["id": key, "error": ["code": -32601, "message": "Unsupported request"]])
      error = "当前不支持请求 \(method)，已拒绝。"
      return
    }
    if detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { yes = nil }
    let turn = p.str("turnId")
    guard !ended, running,
      codex ? p.str("threadId") == sessionID && (p["turnId"] == nil || !turn.isEmpty)
          && acceptTurn(turn, method: method)
        : p.str("sessionId") == sessionID, !stopping
    else {
      rpc.send(["id": key, "result": no])
      return
    }
    let next = Consent(key: key, title: title, detail: detail, yes: yes, no: no, form: form)
    // A replay with the same wire ID replaces the old card. A click
    // already queued for that card cannot answer the replacement.
    if let i = requests.firstIndex(where: { $0.matches(key) }) {
      requests[i] = next
    } else {
      requests.append(next)
    }
    // A nonblocking question must not hide a subsequent approval. Sorting
    // is stable, and the form belongs to its card even while hidden.
    requests.sort { $0.form?.blocking != false && $1.form?.blocking == false }
    changed?(form == nil ? "等待审批" : "等待回答")
  }
  func answer(_ request: Consent) {
    guard !ended, running, !stopping, let i = requests.firstIndex(where: { $0.id == request.id }),
      let result = requests[i].form?.result else { return }
    let pending = requests.remove(at: i)
    rpc.send(["id": pending.key, "result": result])
  }
  func respond(_ request: Consent, allow: Bool) {
    guard !ended, let i = requests.firstIndex(where: { $0.id == request.id }) else { return }
    let pending = requests.remove(at: i)
    rpc.send(["id": pending.key, "result": allow && !stopping ? pending.yes ?? pending.no : pending.no])
  }
}
