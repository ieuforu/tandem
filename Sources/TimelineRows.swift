import SwiftUI

#if LIVE
  @testable import TandemCore
#endif

@MainActor final class RenderMemo<Value> {
  // Source spellings that look identical can have different UTF-16 ranges.
  // Sample bounded bytes for lookup, then check the entire spelling on a
  // hit. A shared prefix, middle and suffix must never count as equality.
  private final class Key: NSObject {
    let text: String
    private let digest: Int
    init(_ text: String) {
      self.text = text
      var hasher = Hasher()
      var source = text
      source.withUTF8 { contents in
        let bytes = UnsafeRawBufferPointer(contents)
        hasher.combine(bytes.count)
        if bytes.count <= 384 {
          hasher.combine(bytes: bytes)
        } else {
          let mid = bytes.count / 2
          hasher.combine(bytes: .init(rebasing: bytes.prefix(128)))
          hasher.combine(bytes: .init(rebasing: bytes[(mid - 64)..<(mid + 64)]))
          hasher.combine(bytes: .init(rebasing: bytes.suffix(128)))
        }
      }
      digest = hasher.finalize()
    }
    override var hash: Int { digest }
    override func isEqual(_ object: Any?) -> Bool {
      guard let other = object as? Key else { return false }
      return self === other || SourceText.identical(text, other.text)
    }
  }
  private final class Entry: NSObject {
    let value: Value
    init(_ value: Value) { self.value = value }
  }
  private let entries = NSCache<Key, Entry>()
  init(count: Int, bytes: Int) {
    entries.countLimit = count
    entries.totalCostLimit = bytes
  }
  func removeAll() { entries.removeAllObjects() }
  subscript(_ key: String) -> Value? {
    get { entries.object(forKey: Key(key))?.value }
    set {
      if let newValue {
        entries.setObject(
          Entry(newValue), forKey: Key(key), cost: max(128, key.utf8.count * 6))
      }
    }
  }
  func value(_ key: String, make: () -> Value) -> Value {
    if let v = self[key] { return v }
    let value = make()
    self[key] = value
    return value
  }
}

struct HistoryPlaceholder: View {
  @ObservedObject var chat: Chat
  var body: some View {
    VStack(spacing: 12) {
      if !chat.error.isEmpty {
        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).font(.title)
        Text("暂时无法打开会话").font(.headline)
      } else if !chat.ready {
        ProgressView().controlSize(.small)
        Text(chat.sessionID.isEmpty ? "正在连接 " + chat.engine.rawValue : "正在读取最近消息…")
          .font(.callout).foregroundStyle(.secondary)
      } else {
        Image(systemName: chat.engine.icon).foregroundStyle(Color.accentColor).font(.largeTitle)
        Text(
          chat.sessionID.isEmpty || chat.title == "新对话"
            ? "想让 \(chat.engine.rawValue) 做什么？" : "未返回历史消息"
        ).font(.title2.weight(.medium))
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

struct TimelineRow {
  enum Content {
    case earlier(Bool, String)
    case group(RunGroup, String?, Bool)
    case reply(Line, String?, String, Bool, Bool)
    case generated(ViewedImageSource, Attachment?)
    case browserCompletion(String)
    case work(String, Bool)
    case badge(ReplyState)
  }
  let id: String
  let content: Content
  private(set) var estimate: CGFloat
  private(set) var changes: ReplyChanges?
  private(set) var showsReplyFooter = false

  mutating func finish(with changes: ReplyChanges?) {
    showsReplyFooter = true
    if (self.changes == nil) != (changes == nil) { estimate += changes == nil ? -36 : 36 }
    self.changes = changes
  }
  var joinedToNext = false
  var isUserMessage: Bool {
    if case .group(let group, _, _) = content { return group.userIndex != nil }
    return false
  }
  // Absence from the full projection's deduplication set can rule a row
  // out. Presence alone cannot prove its identity after regrouping.
  var sourceID: String? {
    switch content {
    case .reply(let line, _, _, _, _): return line.id
    case .group(let group, _, _): return group.id
    case .generated: return id
    default: return nil
    }
  }
  var isToolSummary: Bool {
    guard case .group(let group, _, false) = content else { return false }
    return group.rows.first?.kind == .tool
  }
  func containsNestedTool(_ id: String) -> Bool {
    guard case .group(let group, _, false) = content, group.rows.count > 1,
      group.rows[0].kind == .tool else { return false }
    return group.rows.dropFirst().contains { SourceText.identical($0.id, id) }
  }
  // Only at a history edge, where durable IDs may survive on just one side.
  // Keep no message text in an evicted tab's position. Do not fingerprint
  // temporary rows, attachments or unbounded text on the main thread.
  func hashReadingEdge(into hash: inout Hasher) -> Bool {
    let line: Line
    var text: String
    switch content {
    case .group(let group, _, false) where group.rows.count == 1 && group.rows[0].kind == .user:
      line = group.rows[0]
      text = line.text
    case .reply(let source, _, let piece, _, false):
      line = source
      text = piece
    default: return false
    }
    guard !text.isEmpty, text.utf8.count <= 16_384, line.photos.isEmpty, line.id.utf8.count <= 1024,
      let slash = line.id.firstIndex(of: "/"), slash != line.id.startIndex else { return false }
    hash.combine(line.id[..<slash])
    hash.combine(line.kind == .user)
    // Require byte-identical content. Hashing String directly normalizes
    // combining sequences and can stall a tab switch on a long row.
    text.withUTF8 { bytes in
      hash.combine(bytes.count)
      hash.combine(bytes: UnsafeRawBufferPointer(bytes))
    }
    return true
  }
  enum Reuse { case prose, table, code }
  var reuse: Reuse? {
    // Live responses, image previews and expandable tools own interactive
    // state. Reuse only compact, settled Markdown within this conversation.
    guard changes == nil, case .reply(_, _, let text, _, false) = content, text.utf8.count <= 16_384,
      !text.contains("!["), !text.contains(ReplyWidget.prefix), !text.contains(ReplyGenUI.prefix) else { return nil }
    if text.contains("```") || text.contains("~~~") { return .code }
    return text.contains("|") ? .table : .prose
  }
  // Equality is checked only on mounted rows. A stable row keeps its hosting
  // view, text selection, disclosure state and parsed body.
  func matches(_ other: Self) -> Bool {
    guard showsReplyFooter == other.showsReplyFooter, joinedToNext == other.joinedToNext,
      changes == other.changes else { return false }
    switch (content, other.content) {
    case (.earlier(let a, let b), .earlier(let c, let d)): return a == c && SourceText.identical(b, d)
    case (.browserCompletion(let a), .browserCompletion(let b)): return a == b
    case (.generated(let a, let b), .generated(let c, let d)): return a == c && b?.id == d?.id
    case (.work(let a, let b), .work(let c, let d)): return a == c && b == d
    case (.badge(let a), .badge(let b)): return a == b
    case (.reply(let a, let q, let b, let c, let d), .reply(let x, let r, let y, let z, let w)):
      #if !LEGACY_SUGGESTIONS
        guard a.suggestions == x.suggestions else { return false }
      #endif
      return c == z && d == w && q == r && SourceText.identical(b, y)
        && (!c || SourceText.identical(a.text, x.text))
    case (.group(let a, let b, let c), .group(let x, let y, let z)):
      return b == y && c == z && a.live == x.live && a.rows.count == x.rows.count
        && zip(a.rows, x.rows).allSatisfy { l, r in
          l.id == r.id && l.activity == r.activity && l.label == r.label
            && SourceText.identical(l.text, r.text)
            && l.photos.map(\.id) == r.photos.map(\.id)
        }
    default: return false
    }
  }
}

extension TimelineRow {
  #if !LEGACY_CORE
    @MainActor static func earlier(_ chat: Chat) -> TimelineRow {
      TimelineRow(id: "earlier", content: .earlier(chat.loadingOlder, chat.olderError), estimate: 24)
    }
  #endif
  static func reply(_ line: Line, _ question: String?, _ piece: String, _ i: Int,
    _ final: Bool, _ streaming: Bool) -> TimelineRow {
    // A frozen slice needs the ID for actions, not a snapshot of every
    // growing prefix. MessageTools resolves its full text on demand.
    var source = line
    if !final { source.text = piece }
    return TimelineRow(id: "a/\(line.id)/\(i)",
      content: .reply(source, question, piece, final, streaming),
      estimate: CGFloat(42 + min(32, piece.utf8.count / 90) * 22))
  }
}

// Owned by one feed. Extending a deadline never publishes a SwiftUI change.
// Tasks belong to the row: recycled rows cancel their own sleep and a final
// inertial step needs no extra scroll event to wake the survivors.
@MainActor final class ScrollPriority {
  private var deadline: TimeInterval = 0
  var deferring: Bool { CACurrentMediaTime() < deadline }

  func record(step: CGFloat, at now: TimeInterval, previous: TimeInterval) {
    // A large wheel step or roughly two screens per second on a trackpad.
    if step >= 36 || step >= 1_500 * max(now - previous, 1.0 / 120) {
      deadline = now + 0.10
    }
  }

  func waitForIdle() async throws {
    while true {
      try Task.checkCancellation()
      let remaining = deadline - CACurrentMediaTime()
      guard remaining > 0 else { return }
      try await Task.sleep(for: .seconds(remaining))
    }
  }
}

private struct ScrollPriorityKey: EnvironmentKey {
  static let defaultValue: ScrollPriority? = nil
}
extension EnvironmentValues {
  var feedPriority: ScrollPriority? {
    get { self[ScrollPriorityKey.self] }
    set { self[ScrollPriorityKey.self] = newValue }
  }
}

#if LEGACY_HISTORY_WINDOW && !LEGACY_CORE
  extension Chat {
    var historyCursor: String { earlier }
  }
#endif

#if !LEGACY_HISTORY_WINDOW && !LEGACY_CORE
  private struct HistoryPager: View {
    @ObservedObject var chat: Chat
    let restore: Bool
    let load: () -> Void
    var body: some View {
      let error = restore ? chat.gapError : chat.olderError
      HStack {
        Spacer()
        if chat.loadingOlder {
          ProgressView().controlSize(.small)
        } else {
          let title = restore ? "载入后续消息" : "载入更早的消息"
          Button(error.isEmpty ? title : "载入失败，点此重试", action: load)
            .buttonStyle(.plain).foregroundStyle(.secondary).help(error)
        }
        Spacer()
      }.frame(height: 24)
    }
  }
#endif

struct TimelineRowView: View {
  let priority: ScrollPriority
  let row: TimelineRow
  let chat: Chat
  let hover: MessageHover
  let width: CGFloat
  let style: ReadingStyle
  let paragraphBuffer: ParagraphBuffer?
  let disclose: () -> Void
  let resized: (CGFloat) -> Void
  @ViewBuilder private var bodyContent: some View {
    switch row.content {
    case .earlier(let loading, let error):
      #if !LEGACY_CORE && !LEGACY_HISTORY_WINDOW
        HistoryPager(chat: chat, restore: row.id == "history-gap", load: disclose)
      #elseif !LEGACY_CORE
        HStack {
          Spacer()
          if loading {
            ProgressView().controlSize(.small)
          } else {
            Button(error.isEmpty ? "载入更早的消息" : "载入失败，点此重试") { Task { await chat.older() } }
              .buttonStyle(.plain).foregroundStyle(.secondary).help(error)
          }
          Spacer()
        }.frame(height: 24)
      #else
        EmptyView()
      #endif
    case .group(let group, let durationTurn, let arriving):
      if let first = group.rows.first, first.kind == .user {
        OutgoingBubble(tail: !row.joinedToNext, row: first, arriving: arriving, width: width, hover: hover)
          .modifier(MessageTools(row: first, questionID: nil, chat: chat))
      } else {
        WorkSummary(
          group: group, durationTurn: durationTurn, chat: chat, memory: Timeline.memory(chat.id), inspect: disclose)
      }
    case .reply(let line, let question, let text, _, let streaming):
      VStack(alignment: .leading, spacing: 8) {
        RichReply(text: text, project: chat.projectDirectory, streaming: streaming, columnWidth: width,
          paragraphBuffer: paragraphBuffer, chat: chat, allowsWidgets: true, widgetRow: row.id)
          .frame(maxWidth: .infinity, alignment: .leading)
          .modifier(MessageTools(row: line, questionID: question, chat: chat))
        if let changes = row.changes {
          ReplyChangesButton(changes: changes, chat: chat).id(line.id)
        }
      }
      .padding(.bottom, row.showsReplyFooter ? 32 : 0)
      .overlay {
        let target = line.activityTurn.map(MessageHover.Target.turn) ?? .unscoped(question)
        MessageActions(hover: hover, target: target, alignment: .bottomLeading, hasFooter: row.showsReplyFooter) {
          ReplyFooter(chat: chat, messageID: line.id, turn: line.activityTurn.map(String.init) ?? line.id)
        }
      }
    case .generated(let source, let embedded):
      let project = (source.path as NSString).deletingLastPathComponent
      ViewedImage(source: source, project: project, outputWidth: min(width, 480), embedded: embedded)
        .id(source.key(project, embeddedID: embedded?.id))
    case .browserCompletion(let title):
      HStack(spacing: 7) {
        Image(systemName: "macwindow").accessibilityHidden(true)
        Text("界面操作结束").fixedSize()
        Text(verbatim: title).lineLimit(1).foregroundStyle(.tertiary)
      }.font(.system(size: 13)).foregroundStyle(.secondary)
        .help(title).accessibilityElement(children: .combine)
    case .work(let turn, let expanded):
      WorkDisclosure(chat: chat, turn: turn, expanded: expanded, toggle: disclose)
    case .badge(let phase): ReplyBadge(state: phase)
    }
  }
  var body: some View {
    bodyContent.id(style).font(Font(style.font()))
      .environment(\.feedPriority, priority)
      .frame(width: width, alignment: .leading)
      .fixedSize(horizontal: false, vertical: true)
      .onGeometryChange(for: CGFloat.self) {
        ceil($0.size.height)
      } action: {
        resized($0)
      }
  }
}

// Full history and newly loaded pages use the same row projection. The feed
// owns the scanner cache and decides how a folded range moves its anchor.
@MainActor struct TimelineProjection {
  // Projection immediately before the final contiguous run of tools.
  struct ToolPrefix {
    var input: Int
    var output: Int
    var live: Bool
    let timed: Bool
    let turn: String
    let questionID: String?
  }

  var rows: [TimelineRow]
  let seen: Set<String>
  let landingIndex: Int?
  let projectedUsers: Int?
  private(set) var tail: (index: Int, part: Int)?
  private(set) var toolPrefix: ToolPrefix?
  private(set) var toolsBeforeTail: ToolPrefix?

  init(_ state: Timeline, prepending prepend: Int, finished: Bool,
    retaining previousTail: (index: Int, part: Int)?, prefix: ToolPrefix?, beforeTail: ToolPrefix?,
    slices: inout [String: ReplySlices], onCollapse: (ArraySlice<TimelineRow>, String) -> Void) {
    let chat = state.chat
    let arriving = state.arriving
    // A live prepend reuses the suffix already validated by the feed.
    if prepend > 0 && chat.running {
      tail = previousTail
      toolPrefix = prefix
      toolsBeforeTail = beforeTail
    }
    var next = [TimelineRow]()
    #if !LEGACY_CORE
      if !chat.earlier.isEmpty { next.append(.earlier(chat)) }
    #endif
    var seen = Set<String>()
    var timed = Set<String>()
    var liveTool = false
    var ambiguousReply = false
    let count = prepend > 0 ? prepend : chat.lines.count
    var scannerCount = 0
    #if !LEGACY_PROMPT && !LEGACY_CORE
      let prompt = state.pending != nil || arriving != nil ? chat.pendingUser?.id : nil
    #else
      let prompt: String? = nil
    #endif
    let groups = RunGroup.group(chat.lines.prefix(count), pending: state.pending, currentPrompt: prompt)
    // A pending prompt belongs to a new turn. Keep the previous answer settled.
    let showingPrompt = state.pending != nil && groups.last?.userIndex != nil && groups.last?.questionID == nil
    let activeReply = chat.running && !showingPrompt ? chat.lines.last?.id : nil
    var landingIndex: Int?
    // Leave room for one-to-many Markdown slices and the next send.
    // Reserving the exact group count can immediately double the buffer.
    if groups.count >= 256 {
      let count = min(groups.count, 65_536)
      var capacity = 256
      while capacity < count { capacity *= 2 }
      next.reserveCapacity(capacity)
      seen.reserveCapacity(count)
    }
    let beforeReply = chat.codex && chat.running && state.phase == .working && state.pending == nil
      && groups.count >= 2 && groups.last?.rows[0].kind == .agent
      && groups[groups.count - 2].rows[0].kind == .tool
    let toolEnd = groups.count - (beforeReply ? 1 : 0)
    let firstTool = (groups[..<toolEnd].lastIndex { $0.rows[0].kind != .tool } ?? -1) + 1
    let lastUser = groups.lastIndex { $0.userIndex != nil } ?? -1
    var landingUser = arriving
    #if !LEGACY_PROMPT && !LEGACY_CORE
      if arriving != nil, prompt != nil || chat.promptReceipt != nil {
        let receipt = chat.promptReceipt
        let current = prompt ?? receipt?.local
        let target = current == receipt?.local ? (receipt?.echo?.id ?? current) : current
        // Never let a newly loaded older question inherit the animation.
        landingUser = lastUser >= 0 && groups[lastUser].id == target ? groups[lastUser].userIndex : nil
      }
    #endif
    // Keep generated assets outside collapsible tool details, after the
    // response in their own turn. Never associate by file date or title.
    var completion = Line.BrowserCompletion()
    var outputs = [TimelineRow]()
    func flushOutputs() {
      next.append(contentsOf: outputs)
      outputs.removeAll(keepingCapacity: true)
    }
    // Remember just the last visible prose slice until the turn boundary.
    // Tool groups and browser markers don't own reply actions.
    var lastAnswer: Int?
    var edits = [Data: [Line]]()
    var hasTools = false
    func finishWork() {
      guard hasTools else { return }
      hasTools = false
      let oldCount = next.count
      if Self.foldWork(&next, memory: Timeline.memory(chat.id), onCollapse: onCollapse) != nil,
        let last = lastAnswer {
        lastAnswer = last + next.count - oldCount
      }
    }
    for (index, original) in groups.enumerated() {
      var group = original
      let first = group.rows[0]
      if hasTools || !outputs.isEmpty {
        let newTurn = first.activityTurn != groups[index - 1].rows[0].activityTurn
        if newTurn { finishWork() }
        if newTurn || first.kind == .user {
          // Never fold across a mid-turn user message or report a duration twice.
          hasTools = false
          flushOutputs()
        }
      }
      #if !LEGACY_CORE && !LEGACY_HISTORY_WINDOW
        if prepend == 0, first.kind == .user, first.id == chat.historyWindow.gap {
          next.append(TimelineRow(id: "history-gap", content: .earlier(false, ""), estimate: 24))
        }
      #endif
      if prepend == 0 && index == firstTool && outputs.isEmpty {
        // A later tool correction can turn any member into a group
        // leader. Don't splice a suffix that may reuse a prefix ID.
        var count = 0
        for trailing in groups[index..<toolEnd] {
          if chat.running && trailing.rows.contains(where: { seen.contains($0.id) }) {
            count = 0
            break
          }
          count += trailing.rows.count
        }
        if count > 0 {
          let prefix = ToolPrefix(input: chat.lines.count - count - (beforeReply ? 1 : 0), output: next.count,
            live: liveTool, timed: timed.contains(chat.activeTurn), turn: chat.activeTurn,
            questionID: group.questionID)
          if beforeReply { toolsBeforeTail = prefix }
          else { toolPrefix = prefix }
        }
      }
      if chat.codex && first.kind == .tool {
        for tool in original.rows where tool.activityKind == .edit {
          if let turn = tool.activityTurn { edits[Data(turn.utf8), default: []].append(tool) }
        }
        group.rows.removeAll { item in
          guard let source = ViewedImageSource.generated(item, thread: chat.sessionID),
            seen.insert("generated/" + item.id).inserted else { return false }
          outputs.append(TimelineRow(id: "generated/" + item.id,
            content: .generated(source, item.photos.first), estimate: 300))
          return true
        }
        if group.rows.isEmpty { continue }
      }
      let line = group.rows[0]
      // Malformed/replayed events can repeat IDs. Never let two rows compete
      // for one host in the layout convergence loop.
      guard seen.insert(line.id).inserted else {
        // A missing group makes the raw-to-projected suffix ambiguous.
        ambiguousReply = true
        continue
      }
      if let last = lastAnswer, case .reply(let answer, _, _, _, _) = next[last].content,
        !line.belongsToReply(endingAt: answer) {
        next[last].finish(with: Self.review(answer, in: chat, edits: edits))
        lastAnswer = nil
      }
      if chat.codex, let title = completion.title(of: line) {
        next.append(
          TimelineRow(id: "ui/" + line.id, content: .browserCompletion(title), estimate: 18))
      } else if line.kind == .agent {
        // A short, settled reply without a possible block delimiter is
        // always a single slice. Avoid a dictionary entry, a scanner and
        // a heap-allocated pieces array for each row in deep plain history.
        let active = line.id == activeReply
        if !active && StreamViewport.isSinglePlainPiece(line.text) {
          if !slices.isEmpty { slices[line.id] = nil }
          if !line.text.isEmpty { lastAnswer = next.count }
          next.append(.reply(line, group.questionID, line.text, 0, true, false))
          continue
        }
        scannerCount += 1
        let pieces = slices[line.id, default: ReplySlices()].render(line.text)
        for (i, piece) in pieces.enumerated() {
          let final = i == pieces.count - 1
          let streaming = final && active
          if streaming {
            if index == groups.count - 1 { tail = (next.count, i) }
            else { ambiguousReply = true }
          }
          if final && !line.text.isEmpty { lastAnswer = next.count }
          next.append(.reply(line, group.questionID, piece, i, final, streaming))
        }
      } else {
        var durationTurn: String?
        #if !LEGACY_CORE
          if chat.codex, line.kind == .tool, line.activityTurn != nil,
            !chat.running || line.activityTurn != chat.activeTurn[...] { hasTools = true }
          if line.kind == .tool, let key = line.activityTurn.map(String.init),
            timed.insert(key).inserted
          {
            durationTurn = key
          }
        #endif
        if line.kind == .tool, index > lastUser,
          !chat.codex || line.activityTurn == chat.activeTurn[...]
        {
          group.live = state.phase.tracks(line.activityKind) && group.rows.contains { $0.activity?.state == .active }
          if group.live { liveTool = true }
        }
        let landing = group.userIndex != nil && group.userIndex == landingUser
        if landing { landingIndex = next.count }
        if line.kind == .user, next.last?.isUserMessage == true {
          next[next.count - 1].joinedToNext = true
        }
        next.append(
          TimelineRow(
            id: landing ? "landing" : "m/" + line.id, content: .group(group, durationTurn, landing),
            estimate: line.kind == .tool ? 20 : 60))
      }
    }
    if hasTools, prepend == 0, !chat.running, let turn = groups.last?.rows.first?.activityTurn {
      // Keep a stopped turn visible after the next prompt resets lastStatus.
      let memory = Timeline.memory(chat.id)
      if finished { memory.unfinishedWork.remove(String(turn)) }
      else if state.phase == .failed || state.phase == .stopped || state.phase == .unknown {
        memory.unfinishedWork.insert(String(turn))
      }
    }
    if prepend > 0 || finished { finishWork() }
    if let lastAnswer, prepend > 0 || !chat.running || showingPrompt,
      case .reply(let answer, _, _, _, _) = next[lastAnswer].content {
      next[lastAnswer].finish(with: Self.review(answer, in: chat, edits: edits))
    }
    if prepend == 0 && (firstTool == groups.count || beforeReply) && outputs.isEmpty {
      toolPrefix = ToolPrefix(input: chat.lines.count, output: next.count,
        live: liveTool, timed: timed.contains(chat.activeTurn), turn: chat.activeTurn,
        questionID: groups.last?.questionID)
    }
    // A replayed tool ID can also match an earlier answer outside the
    // suffix. Only a full projection can settle that answer safely.
    if ambiguousReply {
      toolPrefix = nil
      toolsBeforeTail = nil
    }
    projectedUsers = prepend == 0 && !ambiguousReply
      ? (lastUser < 0 ? 0 : (groups[lastUser].userIndex ?? -1) + 1) : nil
    flushOutputs()
    if prepend == 0 && state.phase.showsBadge(liveTool: liveTool) {
      next.append(TimelineRow(id: "phase", content: .badge(state.phase), estimate: 20))
    }
    // Only a full projection accounts for the whole cache. Most rows
    // never own a scanner, so seen.count can hide many removed replies.
    if prepend == 0, slices.count > scannerCount {
      Self.trimSlices(&slices, to: scannerCount, seen: seen, rows: next)
    }
    self.rows = next
    self.seen = seen
    self.landingIndex = landingIndex
  }

  // Only inspect the completed suffix. A user steering message is a hard
  // boundary, even when Codex keeps the same turn ID. Preserve every slice
  // after the last tool, along with any generated assets outside this range.
  static func foldWork(_ items: inout [TimelineRow], memory: RowMemory,
    onCollapse: (ArraySlice<TimelineRow>, String) -> Void) -> Int? {
    guard let last = items.last, case .reply(let answer, _, _, true, false) = last.content,
      let turn = answer.activityTurn, !turn.isEmpty,
      answer.text.utf8.contains(where: { $0 > 32 }) else { return nil }
    var start = items.count
    var lastTool: Int?
    var firstTool: Int?
    var inspecting = false
    scan: while start > 0 {
      let i = start - 1
      switch items[i].content {
      case .reply(let line, _, _, _, _) where line.activityTurn == turn: break
      case .group(let group, _, _) where group.rows[0].kind == .tool && group.rows[0].activityTurn == turn:
        firstTool = i
        if memory.expanded.contains(group.id) { inspecting = true }
        if lastTool == nil { lastTool = i }
      case .browserCompletion where items[i].id.dropFirst(3).prefix(while: { $0 != "/" }) == turn: break
      default: break scan
      }
      start = i
    }
    guard let firstTool, let lastTool else { return nil }
    guard !memory.unfinishedWork.contains(String(turn)) else { return nil }
    let id = "work/" + items[firstTool].id
    // Promote a manually expanded command in this exact range, including
    // when the turn settled while its tab was hidden or evicted.
    if inspecting && memory.workDisclosure[id] == nil { memory.workDisclosure[id] = true }
    let expanded = memory.workDisclosure[id] == true
    let header = TimelineRow(id: id, content: .work(String(turn), expanded), estimate: 22)
    if expanded {
      if case .group(let group, _, let landing) = items[firstTool].content {
        items[firstTool] = TimelineRow(id: items[firstTool].id, content: .group(group, nil, landing), estimate: 20)
      }
      items.insert(header, at: start)
    } else {
      onCollapse(items[start...lastTool], id)
      items.replaceSubrange(start...lastTool, with: [header])
    }
    return start
  }

  // Only the last visible slice of a settled answer owns the review control.
  // A full projection accumulates edit rows before folding the tool groups.
  // A streaming completion only visits the just-finished suffix, once.
  static func review(_ line: Line, in chat: Chat, edits: [Data: [Line]]? = nil) -> ReplyChanges? {
    guard chat.codex, let id = line.activityTurn, !id.isEmpty,
      !chat.running || !id.utf8.elementsEqual(chat.activeTurn.utf8) else { return nil }
    let turn = String(id)
    #if LEGACY_TURN_DIFF || LEGACY_CORE
      let patch: String? = nil
    #elseif LEGACY_FILE_EDITS
      let patch = Timeline.memory(chat.id).completedPatch(chat, turn: turn)
    #else
      let patch = chat.turnDiff.completedPatch(for: turn)
    #endif
    if let edits {
      let lines = edits.isEmpty ? nil : edits[Data(id.utf8)]
      guard lines != nil || patch != nil else { return nil }
      return ReplyChanges.collect((lines ?? [])[...], turn: turn, patch: patch)
    }
    let lines = chat.lines
    var start = lines.endIndex
    while start > 0, let prior = lines[start - 1].activityTurn, prior.utf8.elementsEqual(id.utf8) {
      start -= 1
    }
    return ReplyChanges.collect(lines[start...], turn: turn, patch: patch)
  }

  private static func trimSlices(_ slices: inout [String: ReplySlices], to count: Int,
    seen: Set<String>, rows: [TimelineRow]) {
    guard count > 0 else {
      slices.removeAll()
      return
    }
    // Collect only obsolete keys before mutating the dictionary.
    let removed = slices.keys.filter { !seen.contains($0) }
    for id in removed { slices[id] = nil }
    // A correction can retain the raw ID but turn a reply into a tool,
    // user row or completion. Only that rare case needs a second look.
    guard slices.count > count else { return }
    var keep = [String: ReplySlices](minimumCapacity: count)
    for row in rows {
      guard case .reply(let source, _, _, true, _) = row.content,
        let scanner = slices[source.id] else { continue }
      keep[source.id] = scanner
      if keep.count == count { break }
    }
    slices = keep
  }
}
