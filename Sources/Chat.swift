import SwiftUI
import QuartzCore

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
  // The run loop retains a display link even while paused. Never let its
  // target hold the owner, and invalidate on detach as well as destruction.
  private final class Tick: NSObject {
    weak var clock: DeltaClock?
    @MainActor @objc func fire(_ sender: CADisplayLink) {
      guard let clock, sender === clock.link, !sender.isPaused else { return }
      clock.deliver()
    }
  }

  weak private(set) var view: NSView?
  private var link: CADisplayLink?
  private weak var lastScreen: NSScreen?
  private var nextPolicyCheck: CFTimeInterval = 0
  private var requestedRate = 0
  private var fallback: Task<Void, Never>?
  private var delivery: (() -> Void)?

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

  func schedule(_ action: @escaping () -> Void) {
    guard delivery == nil else { return }
    delivery = action
    armDisplay()
    // A view may disappear, be occluded or change displays after arming.
    // Coalesce work on a cached, hidden tab without waking the display.
    // A headless transport still uses the original 16 ms deadline.
    // Count the batch from the first delta. Starting the sleep only when
    // this task gets a turn would add any backlog on the main actor.
    let delay = link?.isPaused == false ? 40 : (view?.isHiddenOrHasHiddenAncestor == true ? 32 : 16)
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(delay))
    fallback = Task { [weak self] in
      do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
      guard !Task.isCancelled else { return }
      self?.deliver()
    }
  }

  private func deliver() {
    let action = delivery
    cancel()
    action?()
  }

  func cancel() {
    guard delivery != nil else { return }
    delivery = nil
    fallback?.cancel()
    fallback = nil
    link?.isPaused = true
  }
}

struct Line: Identifiable, Sendable {
  enum Kind: Sendable { case user, agent, tool }
  var id: String = UUID().uuidString
  let kind: Kind
  var text: String
  var label: String = ""
  var photos: [Attachment] = []
  var activity: ToolActivity?
}
struct Consent: Identifiable {
  var id = UUID()
  var key: Any
  var title: String
  var detail: String
  var yes: JSON?
  var no: JSON
}
struct Choice: Identifiable {
  let id: String
  let name: String
  var levels: [String] = []
  var acceptsImages = true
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
      results[key] = .codex(turn)
      if let ms = turn["durationMs"] as? Int, ms >= 0 { durations[key] = max(1, ms / 1000) }
      lines += turn.rows("items").compactMap { Chat.line($0, turn: key) }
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

@MainActor final class Chat: ObservableObject, Identifiable {
  weak var readingStore: ReadingStore?
  let id = UUID()
  weak var meter: Meter?
  private(set) var rpc = RPC()
  let engine: Engine
  let cwd: String
  @Published var title: String
  @Published var sessionID: String
  // Publish a scalar so appending to uniquely held storage doesn't copy
  // every historical Line through @Published's get/set accessor.
  let transcript = TranscriptRevision()
  var revision: Int { transcript.value }
  private(set) var textAppends = TextAppendRange()
  // A revision barrier, not a boolean "last change": two events may
  // straddle an unrelated replacement before the next display frame.
  private(set) var toolBarrier = 0
  // Only Activity needs the contents of a running command outside the timeline.
  let commandOutput = TranscriptRevision()
  private enum LineEdit {
    case structural, reply(String), toolSuffix, commandOutput
  }
  private var nextEdit = LineEdit.structural
  // Valid for one exact revision only. Every other edit invalidates it.
  private(set) var prependedCount = 0
  var lines: [Line] = [] {
    didSet {
      prependedCount = 0
      let edit = nextEdit
      nextEdit = .structural
      let next = revision &+ 1
      switch edit {
      case .reply(let id):
        textAppends.record(revision: next, appending: id)
        toolBarrier = next
      case .commandOutput:
        textAppends.record(revision: next, appending: nil)
        commandOutput.value &+= 1
      case .structural, .toolSuffix:
        textAppends.record(revision: next, appending: nil)
        if case .structural = edit { toolBarrier = next }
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
  var durations = [String: Int]()
  private var pendingText = [String: String]()
  private let flushClock = DeltaClock()
  private var usageTask: Task<Void, Never>?
  private var generation = 0
  private var opening = false
  @Published private(set) var link = AgentLink.normal
  private var recovery: Task<Void, Never>?
  private var syncing: Task<Void, Never>?
  private var lastChecked: Date?
  private var lastTurnID = ""
  private var submission = 0
  private var finalized = Set<String>()
  private var settled = Set<String>()
  // nil = no interruption. An empty ID means the start was never acknowledged.
  private var uncertainTurn: String?
  private var pendingUser: Line?
  private var sent = false
  func setStreamingView(_ view: NSView?) {
    guard !ended else { return }
    flushClock.bind(view)
    if running { flushClock.prepare() }
  }
  func clearStreamingView(_ view: NSView) {
    if flushClock.view === view { flushClock.bind(nil) }
  }
  private func enqueue(_ text: String, for key: String) {
    pendingText[key, default: ""] += text
    flushClock.schedule { [weak self] in self?.flushText() }
  }
  func flushText() {
    flushClock.cancel()
    guard !pendingText.isEmpty else { return }
    if pendingText.count == 1, let (key, text) = pendingText.first,
      let last = lines.indices.last, lines[last].kind == .agent, lines[last].id == key {
      pendingText.removeAll(keepingCapacity: true)
      nextEdit = .reply(key)
      lines[last].text.append(text)
      return
    }
    // A single inout modification publishes even interleaved stdout chunks
    // once. Only admit keys resolved within the trailing tool run.
    if lines.last?.kind == .tool {
      var changes = [(Int, String)]()
      var missing = pendingText
      for i in lines.indices.reversed() {
        guard lines[i].kind == .tool else { break }
        if let text = missing.removeValue(forKey: lines[i].id) { changes.append((i, text)) }
        if missing.isEmpty {
          pendingText.removeAll(keepingCapacity: true)
          // Starting or completing a tool still broadcasts the structural
          // change. Only a batch of existing shell output can stay local.
          nextEdit = changes.allSatisfy { lines[$0.0].activity?.kind == .shell }
            ? .commandOutput : .toolSuffix
          Self.applyOutput(changes, to: &lines)
          return
        }
      }
    }
    var next = lines
    for (key, text) in pendingText {
      if let i = next.lastIndex(where: { $0.id == key }) { next[i].text += text }
    }
    pendingText.removeAll(keepingCapacity: true)
    lines = next
  }
  private static func applyOutput(_ changes: [(Int, String)], to lines: inout [Line]) {
    for (index, text) in changes { lines[index].text += text }
  }
  @discardableResult
  func accept(_ page: HistoryPage) -> Bool {
    guard !page.lines.isEmpty || lines.isEmpty else { return false }
    // Do not move the cursor forward past pages that were already read.
    let keepCursor =
      !lines.isEmpty && !page.next.isEmpty
      && lines.first.map { !page.turnIDs.contains($0.turnID) } == true
    let old = lines
    let merged = page.reconciled(with: old)
    generation &+= 1
    if !keepCursor { earlier = page.next }
    olderError = ""
    durations.merge(page.durations) { _, fresh in fresh }
    lastTurnID = page.turnIDs.last ?? ""
    settled.formUnion(page.turnIDs.filter { page.results[$0]?.terminal == true })
    lastStatus = uncertainTurn == nil ? page.status : "unknown"
    if !old.elementsEqual(merged, by: { $0.sameContent(as: $1) }) { lines = merged }
    return true
  }
  func older() async {
    guard codex, !ended, !earlier.isEmpty, !loadingOlder, historyReady, ready else { return }
    let stamp = generation
    loadingOlder = true
    olderError = ""
    defer { loadingOlder = false }
    do {
      let page = try await HistoryPage.read(rpc, id: sessionID, before: earlier)
      guard !ended, stamp == generation else { return }
      prepend(page)
    } catch { if !ended && stamp == generation { olderError = error.localizedDescription } }
  }

  func prepend(_ page: HistoryPage) {
    var ids = Set(lines.map(\.id))
    let unique = ids.count == lines.count
    let prefix = page.lines.filter { ids.insert($0.id).inserted }
    durations.merge(page.durations) { current, _ in current }
    earlier = page.next
    guard !prefix.isEmpty else { return }

    // A user message resets the question and ends the previous tool group.
    // Shared turns may also change duration labels and generated-image placement.
    let newTurns = Set(prefix.map(\.turnID)).union(page.durations.keys)
    let independent = unique && prefix.count == page.lines.count && lines.first?.kind == .user
      && !newTurns.contains("generated") && !newTurns.contains("")
      && !lines.contains { newTurns.contains($0.turnID) || $0.id.hasPrefix("generated/") }
    lines.insert(contentsOf: prefix, at: 0)
    if independent { prependedCount = prefix.count }
  }
  @Published var draft = ""
  @Published var ready = false
  var opened = false
  var changed: ((String) -> Void)?
  @Published var mode: CodexMode = .readOnly
  @Published var contextUsed: Int?
  @Published var contextMax: Int?
  @Published var tokenTotal: Int?
  @Published var running = false {
    didSet { if running && !oldValue { flushClock.prepare() } }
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
  @Published var choices: [Choice] = []
  @Published var selected = ""
  @Published var photos: [Attachment] = []
  @Published var effort = ""
  var choice: Choice? { choices.first { $0.id == selected } }
  var canSend: Bool {
    ready && !running
      && (!photos.isEmpty || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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
    effort = value
    manualEffort = true
  }
  func readSettings(_ thread: JSON, reply: JSON = [:]) {
    let name = reply.str("model").isEmpty ? thread.str("model") : reply.str("model")
    let level =
      reply.str("reasoningEffort").isEmpty
      ? thread.str("reasoningEffort") : reply.str("reasoningEffort")
    if !manualModel { selected = name }
    if !manualEffort {
      effort =
        manualModel && selected != name && choice?.levels.contains(level) != true ? "" : level
      origin = "会话"
    }
  }
  func overrides() -> JSON {
    var result: JSON = [:]
    if manualModel { result["model"] = selected }
    if manualEffort { result["effort"] = effort }
    return result
  }
  func payload(_ question: String, _ pics: [Attachment]) -> [JSON] {
    var result = pics.map { $0.input(codex: codex) }
    if !question.isEmpty { result.append(["type": "text", "text": question]) }
    return result
  }
  @Published var requests: [Consent] = []
  var activeTurn = "", promptID = "", agyStream = "", agyConfigKey = ""
  var attached = false, ended = false, appliedModel = ""
  var codex: Bool { engine == .codex }
  init(_ engine: Engine, _ session: Session?, _ path: String) {
    self.engine = engine
    cwd = path
    sessionID = session?.id ?? ""
    title = session?.title ?? "新对话"
    bindRPC()
  }
  private func bindRPC() {
    let source = rpc
    rpc.onEvent = { [weak self, weak source] method, params, key in
      guard let self, self.rpc === source, !self.ended else { return }
      self.event(method, params, key)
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

  private func resetConnection() {
    rpc.close()
    rpc = RPC()
    bindRPC()
    attached = false
    historyReady = false
    error = ""
  }

  func retryReading() {
    guard codex, !ended, !ready, !running, !opening, !loadingOlder else { return }
    scheduleRecovery(manual: true)
  }

  private func scheduleRecovery(manual: Bool = false) {
    guard codex, !ended, !ready, manual || recovery == nil else { return }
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
        if self.ready { break }
      }
      guard let self, !Task.isCancelled, !self.ended else { return }
      self.recovery = nil
      if self.link != .occupied { self.link = self.ready ? .normal : .offline }
      if !self.ready && self.uncertainTurn != nil {
        self.error += " 本轮结果待确认，没有自动重发。"
      }
    }
  }

  // Only reconcile idle sessions. A new prompt, another page read or a new
  // connection makes the outstanding snapshot ineligible to replace live data.
  func reconcile(force: Bool = false) {
    guard codex, !ended, !opening, !running, !loadingOlder, recovery == nil,
      syncing == nil, !sessionID.isEmpty
    else { return }
    if !ready {
      if link == .offline || link == .occupied { retryReading() }
      return
    }
    guard force || Date().timeIntervalSince(lastChecked ?? .distantPast) >= 45 else { return }
    let stamp = generation
    let ticket = submission
    let rev = revision
    let source = rpc
    link = .refreshing
    syncing = Task { [weak self] in
      guard let self else { return }
      defer {
        self.syncing = nil
        if self.link == .refreshing { self.link = .normal }
      }
      @MainActor func valid() -> Bool {
        !Task.isCancelled && !self.ended && self.ready && !self.running && !self.loadingOlder
          && source === self.rpc && self.generation == stamp && self.submission == ticket
          && self.revision == rev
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
        guard self.accept(page) else {
          self.link = .stale
          return
        }
        self.lastChecked = Date()
        self.readSettings(meta)
        if meta.obj("status").str("type") == "active" || page.status == "inProgress" {
          self.ready = false
          self.link = .occupied
          self.error = "会话仍在执行，请完成后重新连接。"
          return
        }
        self.resolveInterruption(page)
      } catch {
        if valid() { self.link = .stale }
      }
    }
  }

  private func snapshot(_ source: RPC, _ sid: String) async throws -> HistoryPage {
    let anchor = lastTurnID
    let interrupted = uncertainTurn
    let loaded = lines
    var page: HistoryPage
    do {
      page = try await HistoryPage.read(source, id: sid)
      if page.lines.isEmpty {
        try await Task.sleep(for: .milliseconds(180))
        page = try await HistoryPage.read(source, id: sid)
      }
      // Another client may have added more turns than fit on the first page.
      var cursors = Set<String>()
      while !anchor.isEmpty, !page.turnIDs.contains(anchor), !page.next.isEmpty,
        !loaded.contains(where: { $0.turnID != interrupted && page.results[$0.turnID] != nil })
      {
        try Task.checkCancellation()
        guard !ended, source === rpc, cursors.insert(page.next).inserted else {
          throw Issue("历史分页已失效。")
        }
        let prior = try await HistoryPage.read(source, id: sid, before: page.next)
        page.prepend(prior)
      }
    } catch {
      let message = error.localizedDescription.lowercased()
      guard
        [
          "unknown method", "unsupported method", "method not found", "invalid params",
          "unknown variant",
        ].contains(where: message.contains)
      else { throw error }
      let full = try await source.call("thread/read", ["threadId": sid, "includeTurns": true])
        .obj("thread")
      guard full.str("id") == sid else { throw Issue("会话信息不匹配。") }
      page = HistoryPage(full.rows("turns"))
    }
    if !anchor.isEmpty && page.results[anchor] == nil {
      throw Issue("最新记录尚未同步，已保留当前对话。")
    }
    if let interrupted, !interrupted.isEmpty, page.results[interrupted] == nil {
      throw Issue("尚未读到本轮记录，已保留当前对话。")
    }
    return page
  }

  private func resolveInterruption(_ page: HistoryPage) {
    guard let interrupted = uncertainTurn else { return }
    guard !interrupted.isEmpty, let result = page.results[interrupted], result.terminal else {
      lastStatus = "unknown"
      error = "连接已恢复，但未确认上次任务的结果。请核对记录，任务没有自动重发。"
      return
    }
    uncertainTurn = nil
    lastStatus = page.status
    error = result.message
    changed?(result.label)
  }

  func open() async {
    #if DEBUG
      if sessionID == "ui-fixture" {
        ready = true
        return
      }
    #endif
    guard !ended, !opening else { return }
    opening = true
    defer { opening = false }
    do {
      try await rpc.connect(engine, cwd: cwd)
      if codex {
        if !sessionID.isEmpty {
          let sid = sessionID
          let page = try await snapshot(rpc, sid)
          guard !ended, sid == sessionID else { return }
          guard accept(page) else { throw Issue("最近记录暂不可用，已保留当前对话。") }
          historyReady = true
          let thread = try await rpc.call("thread/read", ["threadId": sid, "includeTurns": false])
            .obj("thread")
          guard !ended, thread.str("id") == sid else { throw Issue("会话信息不匹配。") }
          readSettings(thread)
          if thread.obj("status").str("type") == "active" || page.status == "inProgress" {
            link = .occupied
            throw Issue("会话仍在执行，请完成后重新连接。")
          }
          resolveInterruption(page)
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
            (try? await rpc.call("config/read", ["cwd": cwd], timeout: 5))?.obj("config") ?? [:]
          if !manualModel { selected = cfg.str("model") }
          if !manualEffort { effort = cfg.str("model_reasoning_effort") }
          origin = "配置"
        }
        let rows =
          (try? await rpc.call("model/list", ["limit": 100], timeout: 8))?.rows("data") ?? []
        choices = rows.compactMap { row in
          let id = row.str("model")
          let levels = row.rows("supportedReasoningEfforts").map { $0.str("reasoningEffort") }
          return id.isEmpty
            ? nil
            : Choice(
              id: id, name: id, levels: levels,
              acceptsImages: (row["inputModalities"] as? [String])?.contains("image") ?? true)
        }
      } else {
        var params: JSON = ["cwd": cwd, "mcpServers": [JSON]()]
        if !sessionID.isEmpty { params["sessionId"] = sessionID }
        let reply = try await rpc.call(sessionID.isEmpty ? "session/new" : "session/load", params)
        if sessionID.isEmpty { sessionID = reply.str("sessionId") }
        guard !sessionID.isEmpty else { throw Issue("没有返回会话 ID。") }
        flushText()
        config(reply)
        agyStream = ""
      }
      guard !ended, rpc.connected else { throw Issue("CLI 连接已中断。") }
      ready = true
      link = .normal
      lastChecked = Date()
    } catch {
      guard !ended else { return }
      ready = false
      if recovery == nil && link != .occupied { link = .offline }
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
  nonisolated static func line(_ item: JSON, turn: String, started: Bool = false) -> Line? {
    let type = item.str("type")
    let id = turn + "/" + item.str("id")
    switch type {
    case "agentMessage": return Line(id: id, kind: .agent, text: item.str("text"))
    case "userMessage":
      let pics = item.rows("content").compactMap { entry -> Attachment? in
        let url = entry.str("url")
        guard entry.str("type") == "image", url.hasPrefix("data:image/"),
          let comma = url.firstIndex(of: ","),
          let data = Data(base64Encoded: String(url[url.index(after: comma)...]))
        else { return nil }
        return Attachment(data: data)
      }
      let text = item.rows("content").filter { pics.isEmpty || $0.str("type") != "image" }.map {
        $0.str("text").isEmpty ? "[\($0.str("type"))]" : $0.str("text")
      }.joined(separator: "\n")
      return Line(id: id, kind: .user, text: text, photos: pics)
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
      label = "终端 · " + item.str("status")
      text = item.str("command") + "\n" + item.str("aggregatedOutput")
    case "fileChange":
      label = "文件变更 · " + item.str("status")
      text = item.rows("changes").map { $0.str("path") + "\n" + $0.str("diff") }.joined(
        separator: "\n")
    case "imageView":
      label = "查看图片"
      text = item.str("path")
    case "webSearch":
      label = "网页搜索"
      text = item.str("query")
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
    if let i = lines.lastIndex(where: { $0.id == row.id }) {
      if row.kind == .tool && lines[i...].allSatisfy({ $0.kind == .tool }) { nextEdit = .toolSuffix }
      lines[i] = row
    } else {
      if row.kind == .tool { nextEdit = .toolSuffix }
      lines.append(row)
    }
  }
  // Both protocols feed the same text accumulator and terminal-state handler.
  private func receive(_ event: AgentEvent) {
    guard !ended else { return }
    switch event {
    case .item(var row, let final):
      guard !finalized.contains(row.id) else { return }
      flushText()
      if final { finalized.insert(row.id) }
      if row.kind == .user, let i = lines.lastIndex(where: { $0.id == promptID }) {
        if row.photos.isEmpty { row.photos = lines[i].photos }
        if row.text.isEmpty { row.text = lines[i].text }
        lines[i] = row
        promptID = ""
      } else {
        if let old = lines.last(where: { $0.id == row.id }) {
          if row.text.isEmpty || (!final && old.text.hasPrefix(row.text))
            || (row.activity?.kind == .shell && row.text.hasSuffix("\n")
              && old.text.hasPrefix(row.text))
          {
            row.text = old.text
          }
          if row.photos.isEmpty { row.photos = old.photos }
        }
        upsert(row)
      }
    case .delta(let key, let kind, let text):
      guard !finalized.contains(key), !text.isEmpty else { return }
      // Interleaved stdout usually targets one of the newest tools. Walk
      // from the tail just like flushText, including for non-last commands.
      if lines.lastIndex(where: { $0.id == key }) != nil {
        enqueue(text, for: key)
      } else {
        if kind == .tool { nextEdit = .toolSuffix }
        lines.append(Line(id: key, kind: kind, text: text, label: kind == .tool ? "执行中" : ""))
      }
    case .finished(let result):
      flushText()
      guard running else { return }
      if !activeTurn.isEmpty {
        lastTurnID = activeTurn
        settled.insert(activeTurn)
        if !promptID.isEmpty, let i = lines.lastIndex(where: { $0.id == promptID }) {
          lines[i].id = activeTurn + "/pending"
        }
      }
      lastChecked = Date()
      lastStatus = result.status
      error = result.message
      clearTurn()
      changed?(result.label)
    case .disconnected(let reason):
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
          lastStatus = "unknown"
          error += " 任务没有自动重发。"
          if !promptID.isEmpty, let i = lines.lastIndex(where: { $0.id == promptID }) {
            if activeTurn.isEmpty {
              lines.remove(at: i)
              restorePrompt()
            } else {
              lines[i].id = activeTurn + "/pending"
            }
          }
        } else {
          restorePrompt()
          lastStatus = ""
        }
        clearTurn()
        changed?(uncertainTurn == nil ? "消息未发送" : "结果待确认")
      }
      if codex { scheduleRecovery() } else { error += " 请关闭该标签并重新打开会话。" }
    }
  }

  private func restorePrompt() {
    guard let user = pendingUser else { return }
    draft = [user.text, draft].filter { !$0.isEmpty }.joined(separator: "\n")
    photos.insert(contentsOf: user.photos, at: 0)
  }

  private func clearTurn() {
    submission &+= 1
    activeTurn = ""
    agyStream = ""
    running = false
    stopping = false
    sent = false
    pendingUser = nil
    requests = []
    promptID = ""
    finalized.removeAll(keepingCapacity: true)
  }

  func submit() {
    let question = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard canSend else { return }
    guard photos.isEmpty || (codex ? choice?.acceptsImages != false : rpc.images) else {
      error = "当前模型或引擎未声明支持图片，请切换模型或移除图片。"
      return
    }
    let pics = photos
    let user = Line(kind: .user, text: question, photos: pics)
    syncing?.cancel()
    submission &+= 1
    let ticket = submission
    uncertainTurn = nil
    pendingUser = user
    sent = false
    lastStatus = ""
    photos = []
    draft = ""
    running = true
    error = ""
    stopping = false
    activeTurn = ""
    agyStream = ""
    Task {
      guard !ended, running, submission == ticket else { return }
      do {
        if codex && !attached {
          var params = mode.threadParameters(cwd)
          let fresh = sessionID.isEmpty
          if !fresh {
            params["threadId"] = sessionID
            params["excludeTurns"] = true
          }
          let reply = try await rpc.call(fresh ? "thread/start" : "thread/resume", params)
          guard !ended, running, submission == ticket else { return }
          let thread = reply.obj("thread")
          if fresh { sessionID = thread.str("id") }
          guard !sessionID.isEmpty else { throw Issue("无法创建会话。") }
          readSettings(thread, reply: reply)
          guard thread.str("id") == sessionID, thread.obj("status").str("type") != "active"
          else { throw Issue("会话已改变或仍在运行，请重新打开。") }
          if fresh || !thread.rows("turns").isEmpty { try hydrate(thread) }
          attached = true
        }
        if !codex && !selected.isEmpty && selected != appliedModel {
          if agyConfigKey.isEmpty {
            _ = try await rpc.call(
              "session/set_model", ["sessionId": sessionID, "modelId": selected])
          } else {
            _ = try await rpc.call(
              "session/set_config_option",
              ["sessionId": sessionID, "configId": agyConfigKey, "value": selected])
          }
        }
        guard !ended, running, submission == ticket else { return }
        if !codex { appliedModel = selected }
        guard !stopping else {
          restorePrompt()
          finish()
          return
        }
        if lines.isEmpty { title = question.isEmpty ? "图片" : String(question.prefix(42)) }
        sent = true
        promptID = user.id
        lines.append(user)
        let input = payload(question, pics)
        if codex {
          var p: JSON = ["threadId": sessionID, "input": input]
          p.merge(mode.turnParameters(cwd)) { _, new in new }
          p.merge(overrides()) { _, new in new }
          let response = try await rpc.call("turn/start", p)
          if !ended, running, submission == ticket {
            let start = response.obj("turn")
            if !start.str("id").isEmpty { activeTurn = start.str("id") }
            if ["failed", "completed", "interrupted"].contains(start.str("status")) {
              receive(.finished(.codex(start)))
            } else if stopping {
              interrupt()
            }
          }
        } else {
          let response = try await rpc.call(
            "session/prompt", ["sessionId": sessionID, "prompt": input], timeout: 0)
          guard !ended, running, submission == ticket else { return }
          receive(.finished(.acp(response.str("stopReason"))))
        }
      } catch {
        if !ended, running, submission == ticket {
          if sent && codex && (error is RPCTimeout || !activeTurn.isEmpty) {
            receive(.disconnected("未收到发送确认。"))
            rpc.close()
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
    guard running, !stopping else { return }
    stopping = true
    for r in requests { respond(r, allow: false) }
    if codex {
      if !activeTurn.isEmpty { interrupt() }
    } else {
      rpc.send(["method": "session/cancel", "params": ["sessionId": sessionID]])
    }
    let current = submission
    Task {
      try? await Task.sleep(for: .seconds(10))
      if !ended && running && stopping && current == submission {
        receive(.disconnected("未收到停止确认，已断开。"))
        rpc.close()
      }
    }
  }
  func interrupt() {
    let tid = activeTurn
    let ticket = submission
    Task {
      guard !ended, running, stopping, submission == ticket, activeTurn == tid else { return }
      do {
        _ = try await rpc.call(
          "turn/interrupt", ["threadId": sessionID, "turnId": tid], timeout: 8)
      } catch { if running && activeTurn == tid { self.error = error.localizedDescription } }
    }
  }
  func finish(_ reason: String = "") {
    let message = reason.isEmpty ? error : reason
    let status = stopping ? "interrupted" : message.isEmpty ? "completed" : "failed"
    receive(.finished(TurnResult(status: status, message: message)))
  }
  func close() {
    ended = true
    generation &+= 1
    recovery?.cancel()
    syncing?.cancel()
    rpc.onLoss = nil
    rpc.onEvent = nil
    #if TANDEM_RUST
      rpc.onDelta = nil
    #endif
    flushClock.bind(nil)
    flushText()
    usageTask?.cancel()
    ready = false
    rpc.close()
  }
  private func acceptTurn(_ id: String, method: String) -> Bool {
    guard !id.isEmpty else { return true }
    guard !settled.contains(id), activeTurn.isEmpty || activeTurn == id else { return false }
    if activeTurn.isEmpty && (method.hasPrefix("item/") || method.hasPrefix("turn/")) {
      activeTurn = id
    }
    return true
  }
  private func receiveDelta(_ method: String, turn: String, item: String, text: String) {
    receive(.delta(id: turn + "/" + item,
      kind: method == "item/agentMessage/delta" ? .agent : .tool, text: text))
  }
  func event(_ method: String, _ p: JSON, _ requestID: Any?) {
    if let key = requestID {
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
    meter?.receive(method, p)
    if method == "thread/tokenUsage/updated", p.str("threadId") == sessionID {
      usage(p)
      return
    }
    guard running, p.str("threadId") == sessionID else { return }
    if method == "serverRequest/resolved", let key = p["requestId"] {
      requests.removeAll { String(describing: $0.key) == String(describing: key) }
      return
    }
    let turn = p.obj("turn")
    let tid = p.str("turnId").isEmpty ? turn.str("id") : p.str("turnId")
    guard acceptTurn(tid, method: method) else { return }
    switch method {
    case "item/started", "item/completed":
      if let row = Self.line(p.obj("item"), turn: tid, started: method == "item/started") {
        receive(.item(row, final: method == "item/completed"))
      }
    case "item/agentMessage/delta", "item/commandExecution/outputDelta", "item/plan/delta":
      receiveDelta(method, turn: tid, item: p.str("itemId"), text: p.str("delta"))
    case "turn/completed":
      if let ms = turn["durationMs"] as? Int { durations[tid] = max(1, ms / 1000) }
      receive(.finished(.codex(turn)))
    case "error": if p["willRetry"] as? Bool != true { error = p.obj("error").str("message") }
    default: break
    }
  }
  func approval(_ method: String, _ p: JSON, _ key: Any) {
    var no: JSON = ["decision": "decline"]
    var yes: JSON? = ["decision": "accept"]
    var title = "请求执行命令"
    var detail = [p.str("cwd"), p.str("command"), p.str("reason")].filter { !$0.isEmpty }.joined(
      separator: "\n")
    switch method {
    case "item/commandExecution/requestApproval": if p.str("command").isEmpty { yes = nil }
    case "item/fileChange/requestApproval":
      title = "请求修改文件"
      if !p.str("grantRoot").isEmpty {
        title = "请求目录写入权限（可能持续到会话结束）"
        detail += "\n" + p.str("grantRoot")
      }
      detail +=
        "\n"
        + (lines.last(where: { $0.id.hasSuffix("/" + p.str("itemId")) })?.text ?? p.str("grantRoot"))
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
    if let turn = p["turnId"] as? String,
      settled.contains(turn) || (!activeTurn.isEmpty && turn != activeTurn)
    {
      rpc.send(["id": key, "result": no])
      return
    }
    if detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { yes = nil }
    guard running, !stopping,
      codex ? p.str("threadId") == sessionID : p.str("sessionId") == sessionID
    else {
      rpc.send(["id": key, "result": no])
      return
    }
    changed?("等待审批")
    requests.append(Consent(key: key, title: title, detail: detail, yes: yes, no: no))
  }
  func respond(_ request: Consent, allow: Bool) {
    guard requests.contains(where: { $0.id == request.id }) else { return }
    rpc.send(["id": request.key, "result": allow ? request.yes ?? request.no : request.no])
    requests.removeAll { $0.id == request.id }
  }
}
