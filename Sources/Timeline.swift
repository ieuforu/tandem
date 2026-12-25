import SwiftUI

#if LIVE
  @testable import TandemCore
#endif

@MainActor final class RenderMemo<Value> {
  private final class Entry: NSObject {
    let value: Value
    init(_ value: Value) { self.value = value }
  }
  private let entries = NSCache<NSString, Entry>()
  init(count: Int, bytes: Int) {
    entries.countLimit = count
    entries.totalCostLimit = bytes
  }
  subscript(_ key: String) -> Value? {
    get { entries.object(forKey: key as NSString)?.value }
    set {
      if let newValue {
        entries.setObject(
          Entry(newValue), forKey: key as NSString, cost: max(128, key.utf8.count * 6))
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

// Split only between paragraphs outside fenced code. Keep tables and open
// fences intact. A live reply reparses its final slice as it grows.
private struct Slices {
  private var prefix = [String]()
  private var consumed = 0
  private var last = ""
  private var cached = [String]()
  mutating func render(_ text: String) -> [String] {
    if last == text && !cached.isEmpty { return cached }
    if !text.utf8.starts(with: last.utf8) {
      prefix = []
      consumed = 0
    }
    let start = text.utf8.index(text.utf8.startIndex, offsetBy: consumed)
    let tail = text[start...]
    if tail.utf8.count > 480 {
      var begin = tail.startIndex
      var fenced = false
      var lines = 0
      for line in tail.split(separator: "\n", omittingEmptySubsequences: false) {
        let before = fenced
        if line.contains("```") && line.components(separatedBy: "```").count % 2 == 0 {
          fenced.toggle()
        }
        lines += 1
        if !fenced && (before || (line.isEmpty && lines >= 6)) && line.endIndex < tail.endIndex {
          let end = tail.index(after: line.endIndex)
          if end == tail.endIndex { break }
          let part = String(tail[begin..<end])
          prefix.append(part)
          consumed += part.utf8.count
          begin = end
          lines = 0
        }
      }
    }
    last = text
    cached = prefix + [String(text[text.utf8.index(text.utf8.startIndex, offsetBy: consumed)...])]
    return cached
  }
}

private struct TimelineRow {
  enum Content {
    case earlier(Bool, String)
    case group(RunGroup, Int?, Bool)
    case reply(Line, Line?, String, Bool, Bool)
    case generated(ViewedImageSource, Attachment?)
    case browserCompletion(String)
    case badge(ReplyState)
  }
  let id: String
  let content: Content
  let estimate: CGFloat
  var copyMargin: CGFloat {
    if case .reply = content, id.hasSuffix("/0") { return 23 }
    if case .group(let group, _, _) = content, group.userIndex != nil { return 23 }
    return 0
  }
  // Equality is checked only on mounted rows. A stable row keeps its hosting
  // view, text selection, disclosure state and parsed body.
  func matches(_ other: Self) -> Bool {
    switch (content, other.content) {
    case (.earlier(let a, let b), .earlier(let c, let d)): return a == c && b == d
    case (.browserCompletion(let a), .browserCompletion(let b)): return a == b
    case (.generated(let a, let b), .generated(let c, let d)): return a == c && b?.id == d?.id
    case (.badge(let a), .badge(let b)): return a == b
    case (.reply(let a, let q, let b, let c, let d), .reply(let x, let r, let y, let z, let w)):
      return b == y && c == z && d == w && (!c || (a.text == x.text && q?.id == r?.id))
    case (.group(let a, let b, let c), .group(let x, let y, let z)):
      return b == y && c == z && a.live == x.live && a.rows.count == x.rows.count
        && zip(a.rows, x.rows).allSatisfy { l, r in
          l.id == r.id && l.activity == r.activity && l.text == r.text && l.label == r.label
            && l.photos.map(\.id) == r.photos.map(\.id)
        }
    default: return false
    }
  }
}

private struct RowContent: View {
  let row: TimelineRow
  let chat: Chat
  let width: CGFloat
  let resized: (CGFloat) -> Void
  @ViewBuilder var bodyContent: some View {
    switch row.content {
    case .earlier(let loading, let error):
      #if !LEGACY_CORE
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
    case .group(let group, let duration, let arriving):
      if let first = group.rows.first, first.kind == .user {
        OutgoingBubble(row: first, arriving: arriving)
          .modifier(MessageTools(row: first, question: nil, chat: chat, sideCopy: true))
      } else {
        WorkSummary(
          group: group, duration: duration, project: chat.cwd, memory: Timeline.memory(chat.id))
      }
    case .reply(let line, let question, let text, let final, let streaming):
      RichReply(text: text, project: chat.cwd, streaming: streaming)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(
          MessageTools(
            row: line, question: question, chat: chat, finalBlock: final,
            sideCopy: row.copyMargin > 0))
    case .generated(let source, let embedded):
      ViewedImage(source: source, project: (source.path as NSString).deletingLastPathComponent,
        outputWidth: min(width, 480), embedded: embedded).id(source)
    case .browserCompletion(let title):
      HStack(spacing: 7) {
        Image(systemName: "macwindow").accessibilityHidden(true)
        Text("界面操作结束").fixedSize()
        Text(verbatim: title).lineLimit(1).foregroundStyle(.tertiary)
      }.font(.system(size: 13)).foregroundStyle(.secondary)
        .help(title).accessibilityElement(children: .combine)
    case .badge(let phase): ReplyBadge(state: phase)
    }
  }
  var body: some View {
    bodyContent.font(.system(size: 14)).frame(width: width + row.copyMargin, alignment: .leading)
      .fixedSize(horizontal: false, vertical: true)
      .onGeometryChange(for: CGFloat.self) {
        ceil($0.size.height)
      } action: {
        resized($0)
      }
  }
}

private final class PageCanvas: NSView {
  override var isFlipped: Bool { true }
}

// The content scroll view is retained for the three most recent tabs. It
// mounts only visible rows plus a short runway in the direction of travel.
@MainActor final class FeedScroll: NSScrollView {
  struct Anchor {
    let id: String
    let offset: CGFloat
  }
  private final class Mounted {
    var row: TimelineRow
    let view: NSHostingView<RowContent>
    var width: CGFloat
    init(_ row: TimelineRow, _ view: NSHostingView<RowContent>, width: CGFloat) {
      self.width = width
      self.row = row
      self.view = view
    }
  }
  private let canvas = PageCanvas()
  private var rows = [TimelineRow]()
  private var heights = [String: CGFloat]()
  private var offsets = [CGFloat]()
  private var mounted = [String: Mounted]()
  private var slices = [String: Slices]()
  private var total: CGFloat = 0
  private var width: CGFloat = 0
  private var layingOut = false
  private var preparing: Task<Void, Never>?
  // Contiguous, measured rows around the viewport. A scroll within this
  // range needs only the clip view's native translation and thumb movement.
  private var ready = 0..<0
  private var viewport = CGSize.zero
  // Limit both the distance and the number of views for dense tool histories.
  private let reserve = 32
  private var waitingForIdle = false
  private var lastScroll: TimeInterval = 0
  private var lastY: CGFloat = 0
  private var towardsTop = true
  private var pendingSizes = Set<String>()
  private var latestState: Timeline?
  private(set) var stamp = -1
  private var currentPhase: ReplyState = .idle
  private var preview: String?
  private var arriving: Int?
  private var pageState = ""
  private(set) var footer: CGFloat = 0
  private var jumping: Int?
  private var report: ((Bool) -> Void)?
  private var pinned = true
  private var saved: Anchor?
  let chat: Chat
  var reading: Anchor? { pinned ? nil : saved ?? anchor() }
  var visibleIDs: [String] {
    mounted.compactMap { $0.value.view.frame.intersects(contentView.bounds) ? $0.key : nil }
  }
  var maximum: CGFloat { max(0, total - contentView.bounds.height) }
  var y: CGFloat { contentView.bounds.minY }
  init(_ chat: Chat, saved: Anchor?) {
    self.chat = chat
    self.saved = saved
    let memo = Timeline.memory(chat.id)
    if memo.width > 0 {
      width = memo.width
      heights = memo.heights
    }
    pinned = saved == nil
    super.init(frame: .zero)
    drawsBackground = false
    borderType = .noBorder
    hasVerticalScroller = false
    hasHorizontalScroller = false
    verticalScrollElasticity = .allowed
    horizontalScrollElasticity = .none
    canvas.wantsLayer = true
    documentView = canvas
    automaticallyAdjustsContentInsets = false
  }
  required init?(coder: NSCoder) { fatalError() }
  func detach() {
    preparing?.cancel()
    preparing = nil
    report = nil
    latestState = nil
    jumping = nil
    removeFromSuperview()
  }
  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow == nil && window != nil {
      let memo = Timeline.memory(chat.id)
      memo.width = width
      memo.heights = heights
      Timeline.remember(self)
    }
    super.viewWillMove(toWindow: newWindow)
  }
  private func notify() {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.report?(self.pinned)
    }
  }
  override func viewDidHide() {
    super.viewDidHide()
    (superview as? FeedContainer)?.accessory.dismiss()
    preparing?.cancel()
    preparing = nil
  }
  func resumeDisplay() {
    defer { prepareNearby() }
    if let state = latestState, let report {
      let phase = ReplyState.current(chat, fallback: state.phase)
      #if !LEGACY_CORE
        guard
          stamp != chat.revision || currentPhase != phase || preview != nil
            || footer != state.footer
            || pageState != chat.earlier + (chat.loadingOlder ? "*" : "") + chat.olderError
        else {
          if ready.isEmpty && !rows.isEmpty { layoutRows(anchor: reading) }
          return
        }
      #endif
      let current = Timeline(
        chat: chat, pending: chat.running ? state.pending : nil, arriving: nil,
        phase: phase, jump: state.jump, footer: state.footer, follow: state.$follow)
      update(current, notify: report)
    }
  }
  func update(_ state: Timeline, notify: @escaping (Bool) -> Void) {
    // Cached tabs keep their viewport and only need the latest presentation.
    // SwiftUI can skip the update entirely while the hosting view is hidden.
    let resuming = report == nil
    report = notify
    latestState = state
    guard !isHiddenOrHasHiddenAncestor else { return }
    let jump = jumping != nil && jumping != state.jump
    jumping = state.jump
    if jump {
      pinned = true
      saved = nil
    }
    if resuming || jump { self.notify() }
    let insetChanged = footer != state.footer
    if insetChanged {
      footer = state.footer
      rebuildOffsets()
    }
    #if LEGACY_CORE
      let version = stamp &+ 1
      let page = ""
    #else
      let version = chat.revision
      let page = chat.earlier + (chat.loadingOlder ? "*" : "") + chat.olderError
    #endif
    guard
      stamp != version || currentPhase != state.phase || preview != state.pending?.row.id
        || arriving != state.arriving || pageState != page
    else {
      if jump || resuming || insetChanged { layoutRows(anchor: reading) }
      return
    }
    let mark = reading
    stamp = version
    pageState = page
    currentPhase = state.phase
    preview = state.pending?.row.id
    arriving = state.arriving
    var next = [TimelineRow]()
    #if !LEGACY_CORE
      if !chat.earlier.isEmpty {
        next.append(
          TimelineRow(
            id: "earlier", content: .earlier(chat.loadingOlder, chat.olderError), estimate: 24))
      }
    #endif
    var seen = Set<String>()
    var timed = Set<String>()
    var liveTool = false
    let groups = RunGroup.group(chat.lines, pending: state.pending)
    let lastUser = groups.lastIndex { $0.userIndex != nil } ?? -1
    // Keep generated assets outside collapsible tool details, after the
    // response in their own turn. Never associate by file date or title.
    var outputs = [TimelineRow]()
    func flushOutputs() {
      next.append(contentsOf: outputs)
      outputs.removeAll(keepingCapacity: true)
    }
    for (index, original) in groups.enumerated() {
      var group = original
      let first = group.rows[0]
      if !outputs.isEmpty && (first.kind == .user || first.activityTurn != groups[index - 1].rows[0].activityTurn) {
        flushOutputs()
      }
      if chat.codex && first.kind == .tool {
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
      guard seen.insert(line.id).inserted else { continue }
      if chat.codex, let title = line.browserCompletionTitle {
        next.append(
          TimelineRow(id: "ui/" + line.id, content: .browserCompletion(title), estimate: 18))
      } else if line.kind == .agent {
        let pieces = slices[line.id, default: Slices()].render(line.text)
        for (i, piece) in pieces.enumerated() {
          let final = i == pieces.count - 1
          let streaming = final && chat.running && line.id == chat.lines.last?.id
          next.append(
            TimelineRow(
              id: "a/\(line.id)/\(i)",
              content: .reply(line, group.question, piece, final, streaming),
              estimate: CGFloat(42 + min(32, piece.utf8.count / 90) * 22)))
        }
      } else {
        var duration: Int?
        #if !LEGACY_CORE
          if line.kind == .tool, let key = line.activityTurn.map(String.init),
            timed.insert(key).inserted
          {
            duration = chat.durations[key]
          }
        #endif
        if state.phase == .working, line.kind == .tool, index > lastUser,
          !chat.codex || line.activityTurn == chat.activeTurn[...]
        {
          group.live = group.rows.contains { $0.activity?.state == .active }
          if group.live { liveTool = true }
        }
        let landing = group.userIndex != nil && group.userIndex == arriving
        next.append(
          TimelineRow(
            id: landing ? "landing" : "m/" + line.id, content: .group(group, duration, landing),
            estimate: line.kind == .tool ? 20 : 60))
      }
    }
    flushOutputs()
    if state.phase != .idle && state.phase != .done && !liveTool {
      next.append(TimelineRow(id: "phase", content: .badge(state.phase), estimate: 20))
    }
    ready = 0..<0
    rows = next
    rebuildOffsets()
    layoutRows(anchor: mark)
  }
  private func rebuildOffsets() {
    total = 62
    offsets.removeAll(keepingCapacity: true)
    for row in rows {
      offsets.append(total)
      total += (heights[row.id] ?? row.estimate) + gap(row)
    }
    total += footer
  }
  private func gap(_ row: TimelineRow) -> CGFloat {
    if case .reply(_, _, _, false, _) = row.content { return 9 }
    if case .group(let group, _, _) = row.content {
      return group.rows.first?.kind == .tool ? 17 : 21
    }
    return 20
  }
  private func index(at y: CGFloat) -> Int {
    var low = 0
    var high = offsets.count
    while low < high {
      let mid = (low + high) / 2
      if offsets[mid] <= y { low = mid + 1 } else { high = mid }
    }
    return max(0, low - 1)
  }
  private func anchor() -> Anchor? {
    guard !rows.isEmpty else { return nil }
    var i = index(at: y)
    if i + 1 < rows.count && (offsets[i + 1] - gap(rows[i]) <= y || rows[i].id == "earlier") {
      i += 1
    }
    return Anchor(id: rows[i].id, offset: y - offsets[i])
  }
  // Geometry notifications can arrive out of order when a running tool
  // finishes. Treat them as invalidations, never as authoritative heights.
  func sizeChanged(_ id: String, _ height: CGFloat) {
    guard height > 0, heights[id] != height, mounted[id] != nil else { return }
    remeasure(id)
  }
  private func remeasure(_ id: String) {
    let schedule = pendingSizes.isEmpty
    pendingSizes.insert(id)
    guard schedule else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.pendingSizes.isEmpty else { return }
      let ids = self.pendingSizes
      self.pendingSizes.removeAll()
      let mark = self.reading
      var changed = false
      for key in ids {
        guard let entry = self.mounted[key], entry.width == self.width else { continue }
        let h = ceil(entry.view.intrinsicContentSize.height)
        guard h > 0, h.isFinite, h != self.heights[key] else { continue }
        self.heights[key] = h
        changed = true
      }
      guard changed else { return }
      self.rebuildOffsets()
      self.ready = 0..<0
      self.layoutRows(anchor: mark)
    }
  }
  @discardableResult private func mount(_ i: Int) -> Bool {
    let row = rows[i]
    let id = row.id
    let existing = mounted[id]
    if let existing, row.matches(existing.row), existing.width == width {
      return false
    }
    let content = RowContent(row: row, chat: chat, width: width) { [weak self] h in
      self?.sizeChanged(id, h)
    }
    let host: NSHostingView<RowContent>
    if let existing {
      host = existing.view
      existing.row = row
      existing.width = width
      host.rootView = content
      // A reused host can still report the outgoing tool layout during
      // updateNSView. Verify after SwiftUI has applied the new root.
      if case .group = row.content { remeasure(id) }
    } else {
      host = NSHostingView(rootView: content)
      host.sizingOptions = [.intrinsicContentSize]
      if case .group(let group, _, _) = row.content, group.rows.first?.kind == .tool {
        host.clipsToBounds = true
      }
      mounted[id] = Mounted(row, host, width: width)
      canvas.addSubview(host)
    }
    let measured = ceil(host.intrinsicContentSize.height)
    let old = heights[id] ?? row.estimate
    guard measured > 0, measured.isFinite else {
      heights[id] = old
      remeasure(id)
      return false
    }
    heights[id] = measured
    return old != measured
  }
  override func layout() {
    super.layout()
    if viewport != contentView.bounds.size { layoutRows(anchor: reading) }
  }
  private func layoutRows(anchor: Anchor?, ahead: Int? = nil) {
    guard !layingOut, !isHiddenOrHasHiddenAncestor, contentView.bounds.width > 50,
      contentView.bounds.height > 1
    else { return }
    layingOut = true
    defer { layingOut = false }
    viewport = contentView.bounds.size
    let viewH = viewport.height
    let column = min(800, floor(contentView.bounds.width - 48))
    if width != column {
      width = column
      heights.removeAll()
      pendingSizes.removeAll()
      rebuildOffsets()
    }
    let target = anchor.flatMap { mark in
      let local = index(at: y - mark.offset)
      if rows.indices.contains(local), rows[local].id == mark.id { return local }
      return rows.firstIndex { $0.id == mark.id }
    }
    if anchor != nil && target == nil && !rows.isEmpty && !pinned {
      pinned = true
      notify()
    }
    if let ahead, rows.indices.contains(ahead) {
      let started = CACurrentMediaTime()
      let step = ahead < ready.lowerBound ? -1 : 1
      var i = ahead
      var changed = mount(i)
      // When a flick enters dense tool history, prepare a few adjacent
      // short rows per pass. Keep the preparation budget below half a frame.
      while abs(i - ahead) < 5, CACurrentMediaTime() - started < 0.0025,
        rows.indices.contains(i + step),
        step < 0 ? y - offsets[i] < viewH * 2 : offsets[i] - y - viewH < viewH * 2
      {
        i += step
        if mount(i) { changed = true }
      }
      if changed { rebuildOffsets() }
    }
    var top: CGFloat = 0
    var first = 0
    var last = 0
    if !rows.isEmpty {
      // Converge before committing frames. Measuring an estimate can expose
      // another row, especially when jumping straight into a run of tools.
      if pinned {
        // Start at the real tail. A 60-line reply might occupy the entire
        // viewport, so don't eagerly build all the rows a short estimate fits.
        var space = viewH - footer
        var changed = false
        for i in rows.indices.reversed() {
          if mount(i) { changed = true }
          space -= (heights[rows[i].id] ?? rows[i].estimate) + gap(rows[i])
          if space <= 0 { break }
        }
        if changed { rebuildOffsets() }
      }
      while true {
        top =
          pinned
          ? maximum : min(maximum, max(0, target.map { offsets[$0] + (anchor?.offset ?? 0) } ?? y))
        first = index(at: top)
        last = index(at: top + viewH)
        var changed = false
        for i in first...last { if mount(i) { changed = true } }
        if !changed { break }
        rebuildOffsets()
      }
    }
    let size = CGSize(width: contentView.bounds.width, height: max(viewH, total))
    if canvas.frame.size != size { canvas.setFrameSize(size) }
    let start = max(0, first - reserve, index(at: top - viewH * 3.5))
    let end = min(rows.count, last + reserve + 1, index(at: top + viewH * 4.5) + 1)
    var low = start
    var high = min(last + 1, end)
    var keep = Set<String>()
    for i in start..<end {
      let id = rows[i].id
      guard let entry = mounted[id], let h = heights[id], entry.width == width,
        !ready.isEmpty || rows[i].matches(entry.row)
      else {
        if i < first { low = i + 1 }
        continue
      }
      if i == high { high += 1 }
      keep.insert(id)
      let f = NSRect(
        x: floor((size.width - width) / 2), y: offsets[i], width: width + entry.row.copyMargin,
        height: h)
      if entry.view.frame != f { entry.view.frame = f }
    }
    ready = low..<high
    for (id, entry) in mounted where !keep.contains(id) {
      entry.view.removeFromSuperview()
      mounted[id] = nil
    }
    if abs(top - y) > 0.5 { contentView.scroll(to: NSPoint(x: 0, y: top)) }
    lastY = y
    if !rows.isEmpty { saved = nil }
    if !rows.isEmpty && !pinned && maximum == 0 {
      pinned = true
      notify()
    }
    onMetrics?(y, maximum, viewH)
    prepareNearby()
  }

  private var inMotion: Bool { CACurrentMediaTime() - lastScroll < 0.10 }

  // While moving, spend time only on the approaching edge. At rest warm
  // both directions. Re-evaluate indices after every yield (new turns,
  // older pages and direction changes can all invalidate a queued index).
  private func candidate(moving: Bool) -> Int? {
    guard !ready.isEmpty else { return nil }
    let lo = ready.lowerBound
    let hi = ready.upperBound
    let before = y - offsets[lo]
    let after = hi < rows.count ? offsets[hi] - y - viewport.height : .infinity
    let distance = viewport.height * (moving ? 1.6 : 3)
    let up = lo > 0 && before < distance && index(at: y) - lo < reserve
    let down = hi < rows.count && after < distance && hi - index(at: y + viewport.height) <= reserve
    if moving {
      return towardsTop ? (up ? lo - 1 : nil) : (down ? hi : nil)
    }
    if up && (!down || before <= after) { return lo - 1 }
    return down ? hi : nil
  }

  private func prepareNearby() {
    guard preparing == nil || waitingForIdle, !ready.isEmpty, window != nil,
      !isHiddenOrHasHiddenAncestor, candidate(moving: false) != nil
    else { return }
    let wait = inMotion && candidate(moving: true) == nil
    if preparing != nil {
      if wait { return }
      preparing?.cancel()
    }
    let delay = wait ? 100 : (inMotion ? 1 : 4)
    waitingForIdle = wait
    preparing = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
      guard !Task.isCancelled, let self else { return }
      self.preparing = nil
      guard self.window != nil, !self.isHiddenOrHasHiddenAncestor else { return }
      if let i = self.candidate(moving: self.inMotion) {
        self.layoutRows(anchor: self.reading, ahead: i)
      } else if self.inMotion {
        self.prepareNearby()
      }
    }
  }
  var onMetrics: ((CGFloat, CGFloat, CGFloat) -> Void)?
  override func reflectScrolledClipView(_ clip: NSClipView) {
    super.reflectScrolledClipView(clip)
    guard !layingOut, clip === contentView, !rows.isEmpty, window != nil,
      !isHiddenOrHasHiddenAncestor, abs(lastY - y) > 0.1
    else { return }
    (superview as? FeedContainer)?.accessory.dismiss()
    lastScroll = CACurrentMediaTime()
    towardsTop = y < lastY
    let bottom = y >= maximum - (towardsTop ? 0.5 : 3)
    if bottom != pinned {
      pinned = bottom
      notify()
    }
    let top = max(0, min(y, maximum))
    // Avoid writing a clamped origin back into AppKit during elastic scrolling.
    if !ready.isEmpty && viewport == clip.bounds.size
      && ready.contains(index(at: top)) && ready.contains(index(at: top + viewport.height))
    {
      lastY = y
      onMetrics?(top, maximum, viewport.height)
      prepareNearby()
    } else {
      var mark = reading
      // When entering estimated rows above the viewport, hold the first
      // already measured row fixed to the finger, not an estimated origin.
      if towardsTop, !ready.isEmpty, !pinned, y > 0 {
        let i = ready.lowerBound
        if y < offsets[i], offsets[i] < y + viewport.height {
          mark = Anchor(id: rows[i].id, offset: y - offsets[i])
        }
      }
      layoutRows(anchor: mark)
    }
    #if !LEGACY_CORE
      if towardsTop && y < 260 && !pinned && !chat.earlier.isEmpty && chat.olderError.isEmpty
        && !chat.loadingOlder
      {
        Task { [weak chat] in await chat?.older() }
      }
    #endif
  }
}

private final class Thumb: NSView {
  var drag: ((CGFloat) -> Void)?
  private var start: CGFloat = 0
  override func mouseDown(with event: NSEvent) {
    start = event.locationInWindow.y + frame.minY
  }
  override func mouseDragged(with event: NSEvent) {
    drag?(start - event.locationInWindow.y)
  }
  override func draw(_ dirtyRect: NSRect) {
    NSColor.labelColor.withAlphaComponent(0.38).setFill()
    NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 0), xRadius: 4, yRadius: 4).fill()
  }
}

@MainActor final class FeedContainer: NSView {
  let accessory = SelectionAccessory()
  override var isFlipped: Bool { true }
  private(set) var scroll: FeedScroll?
  private let thumb = Thumb()
  private var hover = false
  private var tracker: NSTrackingArea?
  func install(_ view: FeedScroll) {
    scroll = view
    addSubview(view)
    thumb.isHidden = true
    addSubview(thumb)
    view.onMetrics = { [weak self] y, range, height in
      guard let self else { return }
      let h = min(height, max(40, height * height / (height + range)))
      let travel = max(1, height - h - 6)
      self.thumb.frame = NSRect(
        x: self.bounds.width - 14, y: 3 + travel * y / max(1, range), width: 11, height: h)
      self.thumb.isHidden = !self.hover || range < 1
    }
    thumb.drag = { [weak self] at in
      guard let self, let scroll = self.scroll else { return }
      let f = (at - 3) / max(1, self.bounds.height - 6 - self.thumb.bounds.height)
      scroll.contentView.scroll(to: NSPoint(x: 0, y: min(1, max(0, f)) * scroll.maximum))
      scroll.reflectScrolledClipView(scroll.contentView)
    }
  }
  override func layout() {
    super.layout()
    if scroll?.frame != bounds { scroll?.frame = bounds }
  }
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracker { removeTrackingArea(tracker) }
    let area = NSTrackingArea(
      rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self,
      userInfo: nil)
    addTrackingArea(area)
    tracker = area
    if let window {
      hover = bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }
    thumb.isHidden = !hover || (scroll?.maximum ?? 0) < 1
  }
  override func mouseEntered(with event: NSEvent) {
    hover = true
    thumb.isHidden = (scroll?.maximum ?? 0) < 1
  }
  override func mouseExited(with event: NSEvent) {
    hover = false
    thumb.isHidden = true
  }
}

struct Timeline: NSViewRepresentable {
  // A turn can stream many updates while the chat identity and phase stay
  // unchanged. Invalidate the bridge too, then let FeedScroll skip unchanged rows.
  @ObservedObject var chat: Chat
  let pending: Outgoing?
  let arriving: Int?
  let phase: ReplyState
  let jump: Int
  let footer: CGFloat
  @Binding var follow: Bool
  private static var states = [UUID: RowMemory]()
  static func memory(_ id: UUID) -> RowMemory {
    if let saved = states[id] { return saved }
    let next = RowMemory()
    states[id] = next
    return next
  }
  private static var positions = [UUID: FeedScroll.Anchor]()
  static func remember(_ view: FeedScroll) {
    positions[view.chat.id] = view.chat.ended ? nil : view.reading
  }
  static func trim(_ ids: Set<UUID>) {
    states = states.filter { ids.contains($0.key) }
    positions = positions.filter { ids.contains($0.key) }
  }
  func makeNSView(context: Context) -> FeedContainer {
    let wrapper = FeedContainer()
    let view = FeedScroll(chat, saved: Self.positions[chat.id])
    wrapper.install(view)
    return wrapper
  }
  func updateNSView(_ wrapper: FeedContainer, context: Context) {
    wrapper.scroll?.update(self) { new in if follow != new { follow = new } }
  }
  static func dismantleNSView(_ wrapper: FeedContainer, coordinator: ()) {
    guard let view = wrapper.scroll else { return }
    if view.window != nil { remember(view) }
    view.detach()
  }
  func sizeThatFits(_ proposal: ProposedViewSize, nsView: FeedContainer, context: Context)
    -> CGSize?
  {
    proposal.replacingUnspecifiedDimensions(by: CGSize(width: 200, height: 150))
  }
}

// Keep a small working set attached to the window. Detaching an NSHostingView
// would tear down every text selection, scroll view and composer on a tab switch.
struct ConversationShelf: NSViewRepresentable {
  let model: Model
  let selected: Chat
  let collapsed: Bool
  final class Shelf: NSView {
    private final class Page: NSHostingView<Conversation> {
      weak var transcript: FeedScroll?
      func resume() {
        if transcript == nil { transcript = findFeed(in: self) }
        transcript?.resumeDisplay()
      }
      private func findFeed(in node: NSView) -> FeedScroll? {
        if let feed = node as? FeedScroll { return feed }
        for child in node.subviews {
          if let result = findFeed(in: child) { return result }
        }
        return nil
      }
    }
    private var pages = [Page]()
    private weak var retiring: Page?
    override func layout() {
      super.layout()
      if let active = pages.last, active.frame != bounds { active.frame = bounds }
    }
    func activate(_ state: ConversationShelf) {
      // Finish a previous eviction before any same-run-loop reactivation.
      retiring?.removeFromSuperview()
      retiring = nil
      let chat = state.selected
      let changed = pages.last?.rootView.chat !== chat
      if changed { pages.last?.isHidden = true }
      for page in pages where page.rootView.chat.ended { page.removeFromSuperview() }
      pages.removeAll { $0.rootView.chat.ended }
      let page: Page
      let make = {
        Conversation(
          chat: chat, collapsed: state.collapsed, meter: state.model.meter)
      }
      if let i = pages.firstIndex(where: { $0.rootView.chat === chat }) {
        page = pages.remove(at: i)
        if page.rootView.collapsed != state.collapsed { page.rootView = make() }
      } else {
        page = Page(rootView: make())
        page.sizingOptions = []
        page.safeAreaRegions = []
        page.frame = bounds
        addSubview(page)
      }
      pages.append(page)
      if pages.count > 3 {
        let retired = pages.removeFirst()
        retiring = retired
        DispatchQueue.main.async { [weak retired] in retired?.removeFromSuperview() }
      }
      if changed {
        page.frame = bounds
        page.isHidden = false
        // An ancestor hiding a hosting view does not always deliver
        // viewDidUnhide to the nested AppKit scroll view.
        page.resume()
        DispatchQueue.main.async { [weak page] in
          guard let page, !page.isHidden, let w = page.window else { return }
          if let input = w.firstResponder as? NSTextView, input.hasMarkedText() { return }
          ProjectMode.restore(chat)
          @MainActor func editor(_ v: NSView) -> MessageView? {
            if let e = v as? MessageView { return e }
            for child in v.subviews { if let e = editor(child) { return e } }
            return nil
          }
          if let e = editor(page) { w.makeFirstResponder(e) }
        }
      }
    }
  }
  func makeNSView(context: Context) -> Shelf { Shelf() }
  func updateNSView(_ v: Shelf, context: Context) { v.activate(self) }
  func sizeThatFits(_ proposal: ProposedViewSize, nsView: Shelf, context: Context) -> CGSize? {
    proposal.replacingUnspecifiedDimensions(by: CGSize(width: 500, height: 380))
  }
}
