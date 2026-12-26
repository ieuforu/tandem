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
  enum Reuse { case prose, table, code }
  var reuse: Reuse? {
    // Live responses, image previews and expandable tools own interactive
    // state. Reuse only compact, settled Markdown within this conversation.
    guard case .reply(_, _, let text, _, false) = content, text.utf8.count <= 16_384,
      !text.contains("![") else { return nil }
    if text.contains("```") { return .code }
    return text.contains("|") ? .table : .prose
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
  var paragraphBuffer: ParagraphBuffer?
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
      RichReply(text: text, project: chat.cwd, streaming: streaming, columnWidth: width,
        paragraphBuffer: paragraphBuffer)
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
    var index = -1
    var retainedPass = 0
    let view: NSHostingView<RowContent>
    var width: CGFloat
    init(_ row: TimelineRow, _ view: NSHostingView<RowContent>, width: CGFloat) {
      self.width = width
      self.row = row
      self.view = view
    }
  }
  #if SCROLL_TEST
    private var probe = ScrollProbe()
    var cachedSliceCount: Int { slices.count }
    var boundReturnControl: ReturnControl? { latestState?.returnControl }
    var scrollMisses: Int { probe.scrollMisses }
    var scrollMounts: Int { probe.scrollMounts }
    var visibleFrames: [String: CGRect] {
      mounted.compactMapValues { entry in
        entry.view.frame.intersects(contentView.bounds) ? entry.view.frame : nil
      }
    }
    func visibleHost(_ id: String) -> NSView? {
      guard let host = mounted[id]?.view, !host.isHidden,
        host.frame.intersects(contentView.bounds) else { return nil }
      return host
    }
    func resetScrollProbe() { probe = ScrollProbe() }
    func reportScrollProbe() {
      probe.report()
      precondition(probe.discarded == 0, "prefetched a row outside the retained range")
      verifyOffsets()
    }
    func verifyOffsets() {
      var expected: CGFloat = 62
      precondition(rows.count == offsets.count)
      for (i, row) in rows.enumerated() {
        precondition(offsets[i] == expected, "offset mismatch at row \(i)")
        expected += (heights[row.id] ?? row.estimate) + gap(row)
      }
      precondition(total == expected + footer)
    }
  #endif
  private let canvas = PageCanvas()
  private var rows = [TimelineRow]()
  private var tail: (index: Int, part: Int)?
  // Projection immediately before the final contiguous run of tools.
  private struct ToolPrefix {
    let input: Int
    var output: Int
    let live: Bool
    let timed: Bool
    let turn: String
    let question: Line?
  }
  private var toolPrefix: ToolPrefix?
  private(set) var toolUpdates = 0
  private var firstResized = Int.max
  private var lastResized = -1
  private(set) var incrementalUpdates = 0
  #if STREAM_TEST
    private(set) var prependUpdates = 0
    func matchesProjection(_ other: FeedScroll) -> Bool {
      rows.count == other.rows.count && zip(rows, other.rows).allSatisfy { a, b in
        a.id == b.id && a.matches(b)
      }
    }
    func renderedText(for id: String) -> String {
      rows.compactMap { row -> String? in
        guard case .reply(let line, _, let text, _, _) = row.content, line.id == id else { return nil }
        return text
      }.joined()
    }
  #endif
  private var heights = [String: CGFloat]()
  private var offsets = [CGFloat]()
  private var mounted = [String: Mounted]()
  private var layoutPass = 0
  // One inactive host per reply kind, scoped to this feed. Prefetch is the
  // only consumer, so a new root can settle before it reaches the viewport.
  private var spares = [TimelineRow.Reuse: NSHostingView<RowContent>]()
  private var retiring = [NSView]()
  #if SCROLL_TEST
    private(set) var reused = 0
    var pendingRemoval: Int { retiring.count }
  #endif
  private var slices = [String: ReplySlices]()
  private var total: CGFloat = 0
  private var width: CGFloat = 0
  private var layingOut = false
  private var committing = false
  private var pendingWork: TimelineWork = []
  private var needsLayoutPass = false
  private var layoutAnchor: Anchor?
  private(set) var deferredThrough: Int? {
    didSet {
      guard (oldValue == nil) != (deferredThrough == nil) else { return }
      // One change per deferral boundary, never one per streaming update.
      latestState?.returnControl?.refreshPending()
    }
  }
  private var paragraphBuffer: ParagraphBuffer?
  private var lastPrefetch: (index: Int, up: Bool)?
  #if STREAM_TEST
    private(set) var layoutPasses = 0
    private(set) var mergesDuringCommit = 0
    var tailTop: CGFloat? { tail.map { offsets[$0.index] } }
  #endif
  private var preparing: Task<Void, Never>?
  // Contiguous, measured rows around the viewport. A scroll within this
  // range needs only the clip view's native translation and thumb movement.
  private var ready = 0..<0
  private var viewport = CGSize.zero
  // Limit both the distance and the number of views for dense tool histories.
  private let reserve = 32
  private var waitingForIdle = false
  private var lastScroll: TimeInterval = 0
  private var scrollStep: CGFloat = 0
  private var lastY: CGFloat = 0
  private var towardsTop = true
  private var pendingSizes = Set<String>()
  private var latestState: Timeline?
  private(set) var stamp = -1
  private var currentPhase: ReplyState = .idle
  private var preview: String?
  private var arriving: Int?
  private var pageState = ""
  private var pageCursor = ""
  private(set) var footer: CGFloat = 0
  private var jumping: Int?
  private var report: ((Bool) -> Void)?
  private var pinned = true
  private var saved: Anchor?
  private var restorePosition: Anchor?
  private var seek: Task<Void, Never>?
  private var locateRequest: Timeline.FindRequest?
  private var scannedPages = Set<String>()
  private var checkedPreview: Int?

  private var storageKey: String? {
    // ACP replay lines currently have process-local UUIDs.
    chat.codex && !chat.sessionID.isEmpty ? chat.engine.rawValue + "/" + chat.sessionID : nil
  }

  private func persistReading() {
    #if !LEGACY_BOOKMARKS
      guard let store = chat.readingStore, !chat.ended, let key = storageKey else { return }
      store.set(reading.map { ReadingStore.Position(row: $0.id, offset: $0.offset) }, for: key)
    #endif
  }

  private func cancelSeek() {
    seek?.cancel()
    seek = nil
    scannedPages.removeAll()
    checkedPreview = nil
    restorePosition = nil
    locateRequest = nil
  }

  fileprivate func find(_ request: Timeline.FindRequest) {
    cancelSeek()
    locateRequest = request
    startSeek()
  }

  // Load earlier pages only while the owning conversation is visible. A
  // scroll, explicit return, hidden page or newer request wins immediately.
  private func startSeek() {
    guard (restorePosition != nil || locateRequest != nil), seek == nil, !chat.ended,
      window != nil, !isHiddenOrHasHiddenAncestor, latestState != nil,
      viewport.width > 0, viewport.height > 0 else { return }
    // During connection, the preview can be projected before the canonical
    // page arrives. Never rescan the same preview on every prefetch pass.
    if !chat.ready && chat.error.isEmpty {
      guard locateRequest != nil, !chat.lines.isEmpty, checkedPreview != stamp else { return }
      checkedPreview = stamp
    }
    seek = Task { @MainActor [weak self] in
      guard !Task.isCancelled, let self else { return }
      defer { if !Task.isCancelled { self.seek = nil } }
      await self.seekHistory()
    }
  }

  private func seekHistory() async {
    let sid = chat.sessionID
    func current() -> Bool {
      !Task.isCancelled && !chat.ended && chat.sessionID == sid && window != nil
        && !isHiddenOrHasHiddenAncestor && latestState != nil
    }
    var nearest: String?
    var prior: (first: String, count: Int)?
    while current() {
      #if !LEGACY_BOOKMARKS
        if let mark = restorePosition, let key = storageKey,
          chat.readingStore?.position(key)?.row != mark.id { restorePosition = nil }
      #endif
      guard restorePosition != nil || locateRequest != nil else { return }
      if let request = locateRequest {
        let locator = request.locator
        // Older pages prepend messages. Avoid a quadratic rescan of every
        // loaded page; on a replacement or changed boundary search it all.
        var lines = chat.lines[...]
        if let prior, lines.count >= prior.count, lines[lines.count - prior.count].id == prior.first {
          lines = lines.prefix(lines.count - prior.count)
        }
        prior = chat.lines.first.map { ($0.id, chat.lines.count) }
        let scan = Task.detached(priority: .userInitiated) { [lines] () -> (String?, Bool) in
          var fallback: String?
          for line in lines.reversed() where line.kind != .tool {
            if Task.isCancelled { return (nil, false) }
            guard let hit = locator.match(line.text) else { continue }
            if hit.preferred { return (line.id, true) }
            if fallback == nil { fallback = line.id }
          }
          return (fallback, false)
        }
        let match = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
        guard current() else { return }
        if let id = match.0 {
          if match.1, reveal(id, using: locator) { return }
          if nearest == nil { nearest = id }
        }
      }
      #if !LEGACY_CORE
        // Preview data may arrive before the connection is ready. Wait for
        // the subsequent model update rather than throwing away a bookmark.
        if !chat.ready || chat.loadingOlder {
          if chat.error.isEmpty { return }
          break
        }
        let cursor = chat.earlier
        guard !cursor.isEmpty, chat.codex, chat.historyReady, !chat.running, chat.olderError.isEmpty,
          scannedPages.count < 64, scannedPages.insert(cursor).inserted else { break }
        await chat.older()
        guard current() else { return }
        guard chat.earlier != cursor else { break }
        submit(.content)
        await Task.yield()
      #else
        break
      #endif
    }
    guard current() else { return }
    if let nearest, let request = locateRequest, reveal(nearest, using: request.locator) { return }
    let failed = locateRequest?.failed
    #if !LEGACY_BOOKMARKS && !LEGACY_CORE
      if restorePosition != nil, chat.ready && chat.earlier.isEmpty, let key = storageKey {
        chat.readingStore?.set(nil, for: key)
      }
    #endif
    cancelSeek()
    failed?()
  }
  private func reveal(_ match: String, using locator: TranscriptLocator) -> Bool {
    submit(.content)
    var chosen: String?
    for row in rows {
      switch row.content {
      case .reply(let line, _, let piece, _, _) where line.id == match:
        guard let hit = locator.match(piece) else { continue }
        if chosen == nil || hit.preferred { chosen = row.id }
        if !hit.preferred { continue }
      case .group(let group, _, _) where group.id == match: chosen = row.id
      case .browserCompletion where row.id == "ui/" + match: chosen = row.id
      default: continue
      }
      break
    }
    guard let id = chosen ?? rows.first(where: { $0.id == "a/" + match + "/0" })?.id else { return false }
    locateRequest = nil
    scannedPages.removeAll()
    pinned = false
    saved = Anchor(id: id, offset: -84)
    (superview as? FeedContainer)?.accessory.dismiss()
    submit(.viewport)
    // A single Markdown piece can be thousands of lines tall. Refine the
    // vertical offset from TextKit without changing selection or first responder.
    if let host = mounted[id]?.view, host.frame.height > viewport.height - footer - 84 {
      host.layoutSubtreeIfNeeded()
      if let hit = glyphY(in: host, using: locator),
        hit > y + viewport.height - footer - 32 || hit < y + 62 {
        saved = Anchor(id: id, offset: hit - host.frame.minY - 100)
        submit(.viewport)
      }
    }
    notify()
    persistReading()
    return true
  }

  private func glyphY(in node: NSView, using locator: TranscriptLocator) -> CGFloat? {
    if let text = node as? SelectionView, let manager = text.layoutManager,
      let container = text.textContainer, let hit = locator.match(text.string) {
      let glyphs = manager.glyphRange(forCharacterRange: hit.range, actualCharacterRange: nil)
      let rect = manager.boundingRect(forGlyphRange: glyphs, in: container)
        .offsetBy(dx: text.textContainerOrigin.x, dy: text.textContainerOrigin.y)
      if !rect.isEmpty { return text.convert(rect, to: canvas).minY }
    }
    for child in node.subviews where !child.isHidden {
      if let hit = glyphY(in: child, using: locator) { return hit }
    }
    return nil
  }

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
    identifier = NSUserInterfaceItemIdentifier("Tandem.Transcript")
    #if !LEGACY_BOOKMARKS
      if saved == nil, let key = storageKey, let position = chat.readingStore?.position(key) {
        restorePosition = Anchor(id: position.row, offset: position.offset)
      }
    #endif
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
  private func discardSpares() {
    for host in spares.values { host.removeFromSuperview() }
    spares.removeAll(keepingCapacity: true)
  }
  // Jumping across many screens can evict an entire window of SwiftUI
  // graphs. Hide them in the current commit and tear down one small batch
  // per run-loop turn. Never keep more than a single outgoing window.
  private func releaseAfterJump() {
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: .milliseconds(10))
      while let self, !self.retiring.isEmpty {
        let start = CACurrentMediaTime()
        for _ in 0..<3 {
          guard let view = self.retiring.popLast() else { return }
          view.removeFromSuperview()
          if CACurrentMediaTime() - start >= 0.001 { break }
        }
        if self.retiring.isEmpty { return }
        try? await Task.sleep(for: .milliseconds(4))
      }
    }
  }
  private func retire(_ entry: Mounted) {
    let host = entry.view
    func ownsInteraction(_ node: NSView) -> Bool {
      if node is NSScrollView { return true }
      if let view = node as? NSTextView, view.selectedRange().length > 0 { return true }
      return node.subviews.contains(where: ownsInteraction)
    }
    guard entry.width == width, let kind = entry.row.reuse,
      !NSWorkspace.shared.isVoiceOverEnabled,
      (window?.firstResponder as? NSView)?.isDescendant(of: host) != true,
      !ownsInteraction(host)
    else { host.removeFromSuperview(); return }
    // Keep the hosting graph attached, but outside hit testing, visible
    // geometry and accessibility. Never move a selection to another row.
    host.isHidden = true
    host.setFrameOrigin(NSPoint(x: -host.frame.width - 1, y: 0))
    spares.updateValue(host, forKey: kind)?.removeFromSuperview()
  }
  private func releasePresentation() {
    returnMomentum = ReturnMomentum()
    seek?.cancel()
    seek = nil
    locateRequest = nil
    scannedPages.removeAll()
    discardParagraph()
    discardSpares()
    #if !LEGACY_FRAME
      chat.clearStreamingView(self)
    #endif
    preparing?.cancel()
    preparing = nil
    lastPrefetch = nil
  }
  private func discardParagraph() {
    paragraphBuffer?.cancel()
    paragraphBuffer = nil
  }
  func detach() {
    releasePresentation()
    pendingWork = []
    report = nil
    latestState?.returnControl?.unbind(self)
    latestState = nil
    jumping = nil
    removeFromSuperview()
  }
  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow == nil && window != nil {
      releasePresentation()
      let memo = Timeline.memory(chat.id)
      memo.width = width
      // Evicted tabs need their local geometry, not tens of thousands of
      // measurements accumulated by scrolling through older history.
      if heights.count <= 2048 {
        memo.heights = heights
      } else {
        memo.heights = Dictionary(uniqueKeysWithValues: mounted.keys.compactMap { id in
          heights[id].map { (id, $0) }
        })
      }
      Timeline.remember(self)
    }
    super.viewWillMove(toWindow: newWindow)
  }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil && !isHiddenOrHasHiddenAncestor {
      bindClock()
      startSeek()
    }
  }
  private func bindClock() {
    #if !LEGACY_FRAME
      chat.setStreamingView(self)
    #endif
  }
  private func notify() {
    DispatchQueue.main.async { [weak self] in
      guard let self, !self.chat.ended else { return }
      if let control = self.latestState?.returnControl, control.scroll !== self { return }
      self.report?(self.pinned)
    }
  }
  override func viewDidHide() {
    super.viewDidHide()
    (superview as? FeedContainer)?.accessory.dismiss()
    releasePresentation()
  }
  override func viewDidUnhide() {
    super.viewDidUnhide()
    resumeDisplay()
  }
  func resumeDisplay() {
    guard !isHiddenOrHasHiddenAncestor else { return }
    bindClock()
    if !pendingSizes.isEmpty { submit(.measurement) }
    defer { prepareNearby(); startSeek() }
    if let state = latestState, let report {
      let phase = ReplyState.current(chat, fallback: state.phase)
      let pending = chat.running && chat.promptID.isEmpty && chat.activeTurn.isEmpty ? state.pending : nil
      #if !LEGACY_CORE
        guard
          stamp != chat.revision || currentPhase != phase || preview != pending?.row.id
            || jumping != state.jump || arriving != state.arriving
            || footer != state.footer
            || pageState != chat.earlier + (chat.loadingOlder ? "*" : "") + chat.olderError
        else {
          if ready.isEmpty && !rows.isEmpty { submit(.viewport) }
          return
        }
      #endif
      let current = Timeline(
        chat: chat, pending: pending, arriving: state.arriving,
        phase: phase, jump: state.jump, footer: state.footer, follow: state.$follow, returnControl: state.returnControl)
      update(current, notify: report)
    }
  }
  func update(_ state: Timeline, notify: @escaping (Bool) -> Void) {
    // Cached tabs keep their viewport and only need the latest presentation.
    // SwiftUI can skip the update entirely while the hosting view is hidden.
    guard state.chat === chat else { return }
    if state.returnControl !== latestState?.returnControl {
      latestState?.returnControl?.unbind(self)
      state.returnControl?.bind(self)
    }
    report = notify
    latestState = state
    guard !isHiddenOrHasHiddenAncestor else { return }
    submit(.content)
  }

  // Serialize list mutations. AppKit can synchronously re-enter via a bounds
  // change or a SwiftUI callback during measurement. Never change row indices
  // while the previous layout is iterating them.
  private func submit(_ work: TimelineWork) {
    pendingWork.formUnion(work)
    guard !committing else {
      #if STREAM_TEST
        mergesDuringCommit += 1
      #endif
      return
    }
    #if SCROLL_TEST
      let began = ScrollProbe.now()
      let mountStart = probe.mounts.count
      defer { probe.record(work, began, mountStart: mountStart) }
    #endif
    committing = true
    defer {
      committing = false
      if work.contains(.scroll) { persistReading() }
      startSeek()
    }
    while !pendingWork.isEmpty {
      let batch = pendingWork
      pendingWork = []
      guard !isHiddenOrHasHiddenAncestor else { return }
      if batch.contains(.scroll) { applyScroll() }
      // The tail can enter the recovery range before we reach the bottom.
      // Project before mounting stale rows. Recheck after layout below,
      // since measuring estimated heights can also bring the tail closer.
      let returning = batch.contains(.scroll) && deferredThrough != nil && !shouldDeferTail
      if batch.contains(.content) || returning, let state = latestState { project(state) }
      if batch.contains(.measurement) { applyMeasurements() }
      if batch.contains(.viewport) { invalidate(anchor: reading) }
      let moved = needsLayoutPass || !batch.intersection([.scroll, .prefetch]).isEmpty
      if needsLayoutPass {
        let mark = layoutAnchor
        needsLayoutPass = false
        layoutAnchor = nil
        layoutRows(anchor: mark)
      } else if batch.contains(.prefetch), let i = candidate(moving: inMotion) {
        layoutRows(anchor: reading, ahead: i)
      }
      if moved, deferredThrough != nil, !shouldDeferTail, latestState != nil {
        pendingWork.insert(.content)
      }
    }
  }

  private func invalidate(anchor: Anchor?) {
    if !needsLayoutPass { layoutAnchor = anchor }
    needsLayoutPass = true
  }

  private var shouldDeferTail: Bool {
    guard let tail, offsets.indices.contains(tail.index), viewport.height > 0 else { return false }
    return StreamViewport.shouldDefer(
      distanceBelow: offsets[tail.index] - (y + contentView.bounds.height),
      following: pinned, deferred: deferredThrough != nil)
  }

  private func project(_ state: Timeline) {
    let resuming = jumping == nil
    let jump = jumping != nil && jumping != state.jump
    jumping = state.jump
    if jump { pinToLatest() }
    if resuming || jump { self.notify() }
    let insetChanged = footer != state.footer
    if insetChanged {
      total += state.footer - footer
      footer = state.footer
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
      if jump || resuming || insetChanged { invalidate(anchor: reading) }
      return
    }
    #if !LEGACY_STREAM && !LEGACY_CORE
      if let buffer = paragraphBuffer, buffer.item != chat.lines.last?.id { discardParagraph() }
      if stamp != version, currentPhase == state.phase, state.pending == nil, preview == nil,
        arriving == state.arriving, pageState == page, chat.running, shouldDeferTail,
        let line = chat.lines.last, chat.textAppends.accepts(line.id, since: stamp) {
        // Keep stamp at the last rendered version. A structural mutation
        // invalidates the append range even if several flushes were skipped.
        deferredThrough = version
        if width > 0, line.text.utf8.count >= ParagraphBuffer.minimum,
          !line.text.utf8.suffix(ParagraphBuffer.minimum).contains(10) {
          if paragraphBuffer == nil { paragraphBuffer = ParagraphBuffer(item: line.id, width: width) }
          paragraphBuffer?.prepare(line.text)
        }
        if insetChanged { invalidate(anchor: reading) }
        return
      }
    #endif
    deferredThrough = nil
    let mark = reading
    #if !LEGACY_STREAM && !LEGACY_CORE
      if stamp != version, currentPhase == state.phase, state.pending == nil, preview == nil,
        arriving == state.arriving, pageState == page, chat.running,
        let tail, let line = chat.lines.last,
        chat.textAppends.accepts(line.id, since: stamp),
        patchReply(line, at: tail.index, part: tail.part) {
        stamp = version
        incrementalUpdates += 1
        ready = 0..<0
        invalidate(anchor: mark)
        return
      }
    #endif
    #if !LEGACY_TOOLS && !LEGACY_CORE
      if stamp != version, stamp >= chat.toolBarrier, currentPhase == .working,
        state.phase == .working, state.pending == nil, preview == nil,
        arriving == state.arriving, pageState == page, chat.running,
        let toolPrefix, patchTools(after: toolPrefix) {
        stamp = version
        toolUpdates += 1
        ready = 0..<0
        invalidate(anchor: mark)
        return
      }
    #endif
    var prepend = 0
    #if !LEGACY_CORE && !LEGACY_PREPEND
      // A spinner or retry only changes the pager, not the rest of the page.
      if stamp == version, currentPhase == state.phase, preview == nil, state.pending == nil,
        arriving == state.arriving, pageCursor == chat.earlier, rows.first?.id == "earlier" {
        rows[0] = earlierRow()
        pageState = page
        ready = 0..<0
        invalidate(anchor: mark)
        return
      }
      // Project the new turns through the same code as a full rebuild. Only
      // splice across a verified boundary with an unchanged, settled suffix.
      if chat.codex, !chat.running, state.phase == .idle || state.phase == .done,
        currentPhase == state.phase, state.pending == nil, preview == nil,
        arriving == nil, state.arriving == nil, tail == nil, stamp &+ 1 == version,
        chat.prependedCount > 0, rows.first?.id == "earlier",
        rows.dropFirst().first?.id == "m/" + chat.lines[chat.prependedCount].id {
        prepend = chat.prependedCount
      }
    #endif
    toolPrefix = nil
    lastPrefetch = nil
    tail = nil
    stamp = version
    pageState = page
    currentPhase = state.phase
    preview = state.pending?.row.id
    arriving = state.arriving
    var next = [TimelineRow]()
    #if !LEGACY_CORE
      pageCursor = chat.earlier
      if !pageCursor.isEmpty { next.append(earlierRow()) }
    #endif
    var seen = Set<String>()
    var timed = Set<String>()
    var liveTool = false
    let count = prepend > 0 ? prepend : chat.lines.count
    let activeReply = chat.running ? chat.lines.last?.id : nil
    let groups = RunGroup.group(chat.lines.prefix(count), pending: state.pending)
    let firstTool = (groups.lastIndex { $0.rows[0].kind != .tool } ?? -1) + 1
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
      if prepend == 0 && index == firstTool && outputs.isEmpty {
        let count = groups[index...].reduce(0) { $0 + $1.rows.count }
        toolPrefix = ToolPrefix(input: chat.lines.count - count, output: next.count,
          live: liveTool, timed: timed.contains(chat.activeTurn), turn: chat.activeTurn,
          question: group.question)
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
        // A short, settled reply without a possible block delimiter is
        // always a single slice. Avoid a dictionary entry, a scanner and
        // a heap-allocated pieces array for each row in deep plain history.
        let active = line.id == activeReply
        if !active && StreamViewport.isSinglePlainPiece(line.text) {
          if !slices.isEmpty { slices[line.id] = nil }
          next.append(replyRow(line, group.question, line.text, 0, true, false))
          continue
        }
        let pieces = slices[line.id, default: ReplySlices()].render(line.text)
        for (i, piece) in pieces.enumerated() {
          let final = i == pieces.count - 1
          let streaming = final && active
          if streaming { tail = (next.count, i) }
          next.append(replyRow(line, group.question, piece, i, final, streaming))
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
    if prepend == 0 && firstTool == groups.count && outputs.isEmpty {
      toolPrefix = ToolPrefix(input: chat.lines.count, output: next.count,
        live: liveTool, timed: timed.contains(chat.activeTurn), turn: chat.activeTurn,
        question: groups.last?.question)
    }
    flushOutputs()
    if state.phase != .idle && state.phase != .done && !liveTool {
      next.append(TimelineRow(id: "phase", content: .badge(state.phase), estimate: 20))
    }
    ready = 0..<0
    if prepend > 0 {
      rows.replaceSubrange(0..<1, with: next)
      #if STREAM_TEST
        prependUpdates += 1
      #endif
    } else {
      rows = next
      if slices.count > seen.count {
        slices = slices.filter { seen.contains($0.key) }
      }
    }
    rebuildOffsets()
    invalidate(anchor: mark)
  }
  #if !LEGACY_CORE
    private func earlierRow() -> TimelineRow {
      TimelineRow(id: "earlier", content: .earlier(chat.loadingOlder, chat.olderError), estimate: 24)
    }
  #endif
  private func replyRow(_ line: Line, _ question: Line?, _ piece: String, _ i: Int,
    _ final: Bool, _ streaming: Bool) -> TimelineRow {
    // A frozen slice needs the ID for actions, not a snapshot of every
    // growing prefix. MessageTools resolves its full text on demand.
    var source = line
    if !final { source.text = piece }
    return TimelineRow(id: "a/\(line.id)/\(i)",
      content: .reply(source, question, piece, final, streaming),
      estimate: CGFloat(42 + min(32, piece.utf8.count / 90) * 22))
  }

  private func patchTools(after prefix: ToolPrefix) -> Bool {
    guard prefix.turn == chat.activeTurn, prefix.input < chat.lines.count,
      prefix.output <= rows.count else { return false }
    let suffix = chat.lines[prefix.input...]
    // Generated images float past the answer and may cross this boundary.
    // Cross-turn updates and malformed/replayed IDs use the full reconciler.
    var ids = Set<String>()
    for line in suffix {
      guard line.kind == .tool, line.label != "imageGeneration",
        chat.codex ? line.activityTurn == prefix.turn[...] : line.activityTurn == nil,
        ids.insert(line.id).inserted else { return false }
    }
    var replacement = [TimelineRow]()
    var live = prefix.live
    var timed = prefix.timed
    for var group in RunGroup.group(suffix) {
      group.question = prefix.question
      group.live = group.rows.contains { $0.activity?.state == .active }
      live = live || group.live
      var duration: Int?
      #if !LEGACY_CORE
        if !timed && chat.codex { duration = chat.durations[prefix.turn] }
      #endif
      timed = true
      replacement.append(TimelineRow(id: "m/" + group.id,
        content: .group(group, duration, false), estimate: 20))
    }
    if !live { replacement.append(TimelineRow(id: "phase", content: .badge(.working), estimate: 20)) }
    // First tool after a live reply also settles the final Markdown slice.
    if let tail, case .reply(let line, let question, let piece, _, _) = rows[tail.index].content {
      rows[tail.index] = replyRow(line, question, piece, tail.part, true, false)
      self.tail = nil
    }
    rows.replaceSubrange(prefix.output..., with: replacement)
    // The preceding reply may have lost its streaming style. Also cover
    // an append past the previous end when another tool already hid the badge.
    rebuildOffsets(from: max(0, prefix.output - 1))
    return true
  }

  private func patchReply(_ line: Line, at index: Int, part: Int) -> Bool {
    guard case .reply(let old, let question, _, true, true) = rows[index].content,
      old.id == line.id, !chat.codex || line.browserCompletionTitle == nil,
      slices[line.id]?.pieces.count == part + 1 else { return false }
    slices[line.id]?.appendVerified(line.text)
    guard let pieces = slices[line.id]?.pieces else { return false }
    for i in part..<pieces.count {
      let last = i == pieces.count - 1
      let row = replyRow(line, question, pieces[i], i, last, last)
      if i == part { rows[index] = row }
      else { rows.insert(row, at: index + i - part) }
    }
    let added = pieces.count - part - 1
    tail = (index + added, pieces.count - 1)
    toolPrefix?.output += added
    rebuildOffsets(from: index)
    return true
  }

  private func rebuildOffsets(from start: Int = 0) {
    #if SCROLL_TEST
      let began = ScrollProbe.now()
      defer { probe.offsets.append(ScrollProbe.ms(began)) }
    #endif
    firstResized = Int.max
    lastResized = -1
    total = start == 0 ? 62 : offsets[start]
    offsets.removeSubrange(start...)
    for row in rows[start...] {
      offsets.append(total)
      total += (heights[row.id] ?? row.estimate) + gap(row)
    }
    total += footer
  }
  // A measurement changes only the heights. Recompute the measured span
  // and translate the remaining positions without looking up any old rows.
  @discardableResult private func measure(_ height: CGFloat, at index: Int) -> Bool {
    let row = rows[index]
    let previous = heights.updateValue(height, forKey: row.id) ?? row.estimate
    guard previous != height else { return false }
    firstResized = min(firstResized, index)
    lastResized = max(lastResized, index)
    return true
  }
  private func updateOffsets() {
    guard firstResized <= lastResized else { return }
    #if SCROLL_TEST
      let began = ScrollProbe.now()
      defer { probe.offsets.append(ScrollProbe.ms(began)) }
    #endif
    let end = lastResized + 1
    let prior = end < rows.count ? offsets[end] : total - footer
    var position = offsets[firstResized]
    for i in firstResized...lastResized {
      let row = rows[i]
      offsets[i] = position
      position += (heights[row.id] ?? row.estimate) + gap(row)
    }
    firstResized = Int.max
    lastResized = -1
    let delta = position - prior
    guard delta != 0 else { return }
    total += delta
    offsets.withUnsafeMutableBufferPointer { values in
      for i in end..<values.count { values[i] += delta }
    }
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
      self.submit(.measurement)
    }
  }
  private func applyMeasurements() {
    let ids = pendingSizes
    pendingSizes.removeAll(keepingCapacity: true)
    let mark = reading
    for key in ids {
      guard let entry = mounted[key], entry.width == width else { continue }
      let i = entry.index
      guard rows.indices.contains(i), rows[i].id == key, rows[i].matches(entry.row) else { continue }
      let h = ceil(entry.view.intrinsicContentSize.height)
      guard h > 0, h.isFinite, h != heights[key] else { continue }
      measure(h, at: i)
    }
    guard firstResized <= lastResized else { return }
    updateOffsets()
    ready = 0..<0
    invalidate(anchor: mark)
  }
  @discardableResult private func mount(_ i: Int, preparing: Bool = false) -> Bool {
    let row = rows[i]
    let id = row.id
    let existing = mounted[id]
    // Invalidation clears the measured range before changing any rows or
    // widths. Scrolling through it does not need another rich-text comparison.
    if let existing, existing.width == width,
      (existing.index == i && ready.contains(i)) || row.matches(existing.row) {
      return false
    }
    #if SCROLL_TEST
      let began = ScrollProbe.now()
      defer { probe.mounts.append(ScrollProbe.ms(began)) }
    #endif
    var buffer: ParagraphBuffer?
    if deferredThrough == nil, let pending = paragraphBuffer,
      case .reply(let line, _, _, true, _) = row.content, pending.item == line.id {
      pending.stop()
      buffer = pending
      paragraphBuffer = nil
    }
    let content = RowContent(row: row, chat: chat, width: width, paragraphBuffer: buffer) { [weak self] h in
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
    } else if preparing, let kind = row.reuse, let spare = spares.removeValue(forKey: kind) {
      host = spare
      host.rootView = content
      host.isHidden = false
      mounted[id] = Mounted(row, host, width: width)
      remeasure(id)
      #if SCROLL_TEST
        reused += 1
      #endif
    } else {
      host = NSHostingView(rootView: content)
      host.sizingOptions = [.intrinsicContentSize]
      // The timeline owns the header/footer insets. A row follows its frame,
      // not the clip view's changing safe area during a scroll.
      host.safeAreaRegions = []
      if case .group(let group, _, _) = row.content, group.rows.first?.kind == .tool {
        host.clipsToBounds = true
      }
      mounted[id] = Mounted(row, host, width: width)
      canvas.addSubview(host)
    }
    let measured = ceil(host.intrinsicContentSize.height)
    guard measured > 0, measured.isFinite else {
      if heights[id] == nil { heights[id] = row.estimate }
      remeasure(id)
      return false
    }
    return measure(measured, at: i)
  }
  override func layout() {
    super.layout()
    if viewport != contentView.bounds.size { submit(.viewport) }
  }
  private func layoutRows(anchor initial: Anchor?, ahead: Int? = nil) {
    guard !layingOut, !isHiddenOrHasHiddenAncestor, contentView.bounds.width > 50,
      contentView.bounds.height > 1
    else { return }
    #if STREAM_TEST
      layoutPasses += 1
    #endif
    layingOut = true
    defer { layingOut = false }
    let resized = viewport != contentView.bounds.size
    viewport = contentView.bounds.size
    let viewH = viewport.height
    let column = min(800, floor(contentView.bounds.width - 48))
    if width != column {
      discardParagraph()
      discardSpares()
      ready = 0..<0
      width = column
      heights.removeAll()
      pendingSizes.removeAll()
      rebuildOffsets()
    }
    var anchor = initial
    // Restore synchronously on the first projection containing the target.
    // Until then show the newest available page, never an estimated gap.
    if ahead == nil, let mark = restorePosition, rows.contains(where: { $0.id == mark.id }) {
      restorePosition = nil
      scannedPages.removeAll()
      #if !LEGACY_BOOKMARKS
        if let key = storageKey, chat.readingStore?.position(key)?.row == mark.id {
          pinned = false
          anchor = mark
          notify()
        }
      #endif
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
    // A resize invalidates the candidate as well as its distances. The next
    // prepareNearby() will pick a fresh candidate after measuring the viewport.
    if let ahead, !resized, !ready.isEmpty, rows.indices.contains(ahead) {
      let started = CACurrentMediaTime()
      let up = ahead < ready.lowerBound
      let limit = up ? index(at: y) - reserve : index(at: y + viewH) + reserve
      var distance = up ? y - offsets[ahead + 1] : offsets[ahead] - y - viewH
      let budget = StreamViewport.prefetchBudget(
        moving: inMotion, remaining: distance, step: scrollStep, height: viewH)
      var i = ahead
      // Use measured heights, not stale estimates. One tall block can consume
      // the entire runway. Don't build more hosts than this pass will retain.
      while rows.indices.contains(i), up ? i >= limit : i <= limit {
        let row = rows[i]
        if i != ahead, case .reply(_, _, let text, _, _) = row.content, text.utf8.contains(UInt8(ascii: "\n")) {
          break // Give a multiline reply its own main-thread turn.
        }
        mount(i, preparing: true)
        distance += (heights[row.id] ?? row.estimate) + gap(row)
        guard distance < viewH * 1.75, abs(i - ahead) < 5,
          CACurrentMediaTime() - started < budget else { break }
        i += up ? -1 : 1
      }
      updateOffsets()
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
        if changed { updateOffsets() }
      }
      // A resized or restored row may be shorter than its saved offset.
      // Measure the anchor itself first, even if the estimate skips past it.
      if !pinned, let target, mount(target) { updateOffsets() }
      while true {
        let position = target.map { i in
          let height = heights[rows[i].id] ?? rows[i].estimate
          return offsets[i] + min(anchor?.offset ?? 0, max(0, height - 1))
        }
        top = pinned ? maximum : min(maximum, max(0, position ?? y))
        first = index(at: top)
        last = index(at: top + viewH)
        var changed = false
        for i in first...last { if mount(i) { changed = true } }
        if !changed { break }
        updateOffsets()
      }
    }
    let size = CGSize(width: contentView.bounds.width, height: max(viewH, total))
    if canvas.frame.size != size { canvas.setFrameSize(size) }
    // Keep a margin beyond the warm window for reversals without asking
    // dozens of distant SwiftUI hosts to participate in every display pass.
    let margin = viewH * 2.1
    let start = max(0, first - reserve, index(at: top - margin))
    let end = min(rows.count, last + reserve + 1, index(at: top + viewH + margin) + 1)
    var low = start
    var high = min(last + 1, end)
    // Mark mounted objects in place. Rebuilding a string set every display
    // pass was paying for hashing and allocations even if nothing changed.
    layoutPass &+= 1
    var kept = 0
    for i in start..<end {
      let id = rows[i].id
      guard let entry = mounted[id], let h = heights[id], entry.width == width,
        !ready.isEmpty || rows[i].matches(entry.row)
      else {
        if i < first { low = i + 1 }
        continue
      }
      if i == high { high += 1 }
      entry.index = i
      entry.retainedPass = layoutPass
      kept += 1
      let f = NSRect(
        x: floor((size.width - width) / 2), y: offsets[i], width: width + entry.row.copyMargin,
        height: h)
      // An estimate above the viewport moved every row equally. A translation
      // doesn't need to invalidate each hosted SwiftUI view's layout.
      let current = entry.view.frame
      if current.size != f.size { entry.view.frame = f }
      else if current.origin != f.origin { entry.view.setFrameOrigin(f.origin) }
    }
    ready = low..<high
    let largeJump = pinned && retiring.isEmpty && mounted.count - kept >= 6
      && !NSWorkspace.shared.isVoiceOverEnabled
    // Removing from a dictionary while iterating it copies every entry.
    // Capture only the few outgoing IDs, then remove them in a second pass.
    var outgoing = [String]()
    if kept < mounted.count {
      for (id, entry) in mounted where entry.retainedPass != layoutPass { outgoing.append(id) }
    }
    for id in outgoing {
      guard let entry = mounted.removeValue(forKey: id) else { continue }
      #if SCROLL_TEST
        if entry.index < 0 { probe.discarded += 1 }
      #endif
      if largeJump, (window?.firstResponder as? NSView)?.isDescendant(of: entry.view) != true {
        entry.view.isHidden = true
        retiring.append(entry.view)
      } else {
        retire(entry)
      }
    }
    if largeJump && !retiring.isEmpty { releaseAfterJump() }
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
    // A screen of tall blocks buys time without keeping several expensive
    // tables and photos in every window layout. A run of short tool rows
    // consumes more mounts per scroll step, so keep its longer runway.
    func needsMore(_ distance: CGFloat, rows: @autoclosure () -> Int) -> Bool {
      let extended = viewport.height * (moving ? 1.25 : 1.75)
      guard distance < extended else { return false }
      let count = rows()
      guard count < reserve else { return false }
      return distance < CGFloat(count) * 64 || distance < viewport.height * (moving ? 0.8 : 1)
    }
    let up = lo > 0 && needsMore(before, rows: index(at: y) - lo)
    let down = hi < rows.count && needsMore(after, rows: hi - 1 - index(at: y + viewport.height))
    if moving {
      return towardsTop ? (up ? lo - 1 : nil) : (down ? hi : nil)
    }
    if up && (!down || before <= after) { return lo - 1 }
    return down ? hi : nil
  }

  private func prefetchMarkdown(at start: Int) {
    let up = start < ready.lowerBound
    if let last = lastPrefetch, last.up == up, abs(last.index - start) < 4 { return }
    lastPrefetch = (start, up)
    var texts = [String]()
    for step in 0..<16 {
      let i = up ? start - step : start + step
      guard rows.indices.contains(i), texts.count < 5 else { break }
      if case .reply(_, _, let text, _, false) = rows[i].content { texts.append(text) }
    }
    if !texts.isEmpty { RichReply.prefetch(texts) }
  }

  private func prepareNearby() {
    guard preparing == nil || waitingForIdle, !ready.isEmpty, window != nil,
      !isHiddenOrHasHiddenAncestor, candidate(moving: false) != nil
    else { return }
    let moving = inMotion
    let wait = moving && candidate(moving: true) == nil
    if !wait, let start = candidate(moving: moving) { prefetchMarkdown(at: start) }
    if preparing != nil {
      if wait { return }
      preparing?.cancel()
    }
    // A coalesced timer can let a fling overtake the prepared rows. Only
    // constrain the delay while actively filling the approaching edge.
    let urgent = moving && !wait
    let delay = wait ? 100 : (urgent ? 1 : 4)
    waitingForIdle = wait
    preparing = Task { [weak self] in
      do {
        try await Task.sleep(for: .milliseconds(delay), tolerance: urgent ? .zero : nil)
      } catch { return }
      guard !Task.isCancelled, let self else { return }
      self.preparing = nil
      guard self.window != nil, !self.isHiddenOrHasHiddenAncestor else { return }
      if self.candidate(moving: self.inMotion) != nil {
        self.submit(.prefetch)
      } else if self.inMotion {
        self.prepareNearby()
      }
    }
  }
  private var returnMomentum = ReturnMomentum()
  override func scrollWheel(with event: NSEvent) {
    if returnMomentum.active {
      let step: ReturnMomentum.Event
      if !event.phase.intersection([.mayBegin, .began, .changed]).isEmpty {
        step = .direct
      } else if !event.momentumPhase.isEmpty {
        step = event.momentumPhase.intersection([.ended, .cancelled]).isEmpty ? .momentum : .momentumEnded
      } else if !event.phase.intersection([.stationary, .ended]).isEmpty {
        step = .lifted
      } else {
        step = .direct  // Conventional wheel or cancelled touch.
      }
      if returnMomentum.consume(step, at: CACurrentMediaTime()) { return }
    }
    super.scrollWheel(with: event)
  }
  private func pinToLatest() {
    // Programmatic movement inside layoutRows bypasses applyScroll. The
    // quote pill is in viewport coordinates, independent of the text row.
    (superview as? FeedContainer)?.accessory.dismiss()
    cancelSeek()
    returnMomentum.jump(at: CACurrentMediaTime())
    pinned = true
    saved = nil
    persistReading()
  }
  @discardableResult func returnToLatest() -> Bool {
    guard window != nil, !isHiddenOrHasHiddenAncestor, !chat.ended,
      let state = latestState, state.chat === chat, state.returnControl?.scroll === self
    else { return false }
    pinToLatest()
    // Apply the latest projection and scroll in the same commit. Avoid
    // invalidating the composer and title bar just to change the viewport.
    submit([.content, .viewport])
    notify()
    return true
  }
  var onMetrics: ((CGFloat, CGFloat, CGFloat) -> Void)?
  override func reflectScrolledClipView(_ clip: NSClipView) {
    super.reflectScrolledClipView(clip)
    guard !layingOut, clip === contentView, !rows.isEmpty, window != nil,
      !isHiddenOrHasHiddenAncestor, abs(lastY - y) > 0.1
    else { return }
    submit(.scroll)
  }
  private func applyScroll() {
    guard !rows.isEmpty else { return }
    if restorePosition != nil || locateRequest != nil { cancelSeek() }
    (superview as? FeedContainer)?.accessory.dismiss()
    lastScroll = CACurrentMediaTime()
    scrollStep = abs(y - lastY)
    towardsTop = y < lastY
    let bottom = y >= maximum - (towardsTop ? 0.5 : 3)
    if bottom != pinned {
      pinned = bottom
      notify()
    }
    let top = max(0, min(y, maximum))
    // Avoid writing a clamped origin back into AppKit during elastic scrolling.
    if !ready.isEmpty && viewport == contentView.bounds.size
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
      invalidate(anchor: mark)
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

@MainActor final class ReturnControl: ObservableObject {
  private(set) weak var scroll: FeedScroll?
  @Published private(set) var pending = false

  fileprivate func bind(_ view: FeedScroll) {
    scroll = view
    refreshPending()
  }
  fileprivate func unbind(_ view: FeedScroll) {
    guard scroll === view else { return }
    scroll = nil
    refreshPending()
  }
  fileprivate func refreshPending() {
    guard pending != (scroll?.deferredThrough != nil) else { return }
    // Publish outside updateNSView. Resolve the owner at delivery time,
    // since the previous feed can be dismantled after its replacement binds.
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      let value = self.scroll?.deferredThrough != nil
      if self.pending != value { self.pending = value }
    }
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
  var returnControl: ReturnControl? = nil
  #if !LEGACY_TRANSCRIPT
    @ObservedObject private var transcript: TranscriptRevision

    init(chat: Chat, pending: Outgoing?, arriving: Int?, phase: ReplyState,
      jump: Int, footer: CGFloat, follow: Binding<Bool>, returnControl: ReturnControl? = nil) {
      self.chat = chat
      self.transcript = chat.transcript
      self.pending = pending
      self.arriving = arriving
      self.phase = phase
      self.jump = jump
      self.footer = footer
      self._follow = follow
      self.returnControl = returnControl
    }
  #endif

  struct FindRequest {
    let locator: TranscriptLocator
    let failed: @MainActor () -> Void
  }
  private static var pendingFind = [UUID: FindRequest]()
  private static let feeds = NSMapTable<NSUUID, FeedScroll>(keyOptions: .strongMemory, valueOptions: .weakMemory)
  static func find(_ query: String, in chat: Chat, snippet: String = "",
    failed: @escaping @MainActor () -> Void = {}) {
    guard !query.isEmpty, !chat.ended else { return }
    let request = FindRequest(locator: TranscriptLocator(query, snippet: snippet), failed: failed)
    if let feed = feeds.object(forKey: chat.id as NSUUID) {
      feed.find(request)
    } else {
      pendingFind[chat.id] = request
    }
  }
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
    pendingFind = pendingFind.filter { ids.contains($0.key) }
  }
  func makeNSView(context: Context) -> FeedContainer {
    let wrapper = FeedContainer()
    let view = FeedScroll(chat, saved: Self.positions[chat.id])
    wrapper.install(view)
    Self.feeds.setObject(view, forKey: chat.id as NSUUID)
    if let request = Self.pendingFind.removeValue(forKey: chat.id) { view.find(request) }
    return wrapper
  }
  func updateNSView(_ wrapper: FeedContainer, context: Context) {
    wrapper.scroll?.update(self) { new in if follow != new { follow = new } }
  }
  static func dismantleNSView(_ wrapper: FeedContainer, coordinator: ()) {
    guard let view = wrapper.scroll else { return }
    if feeds.object(forKey: view.chat.id as NSUUID) === view {
      feeds.removeObject(forKey: view.chat.id as NSUUID)
    }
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
      var feed: FeedScroll? {
        if transcript == nil { transcript = findFeed(in: self) }
        return transcript
      }
      func resume() {
        feed?.resumeDisplay()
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
    private var pending: ConversationShelf?
    private weak var currentModel: Model?

    // Route only to the active page. The other hosting views keep their own
    // scroll state and can still be alive when the selection changes.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
      let keys: NSEvent.ModifierFlags = [.command, .option, .shift, .control]
      guard event.type == .keyDown, event.keyCode == 125,
        event.modifierFlags.intersection(keys) == [.command, .option],
        let window, event.window === window, window.attachedSheet == nil,
        let page = pages.last, page.rootView.chat === currentModel?.chat,
        let feed = page.feed, feed.chat === page.rootView.chat, feed.reading != nil
      else { return super.performKeyEquivalent(with: event) }
      if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor || editor.hasMarkedText() {
        return false
      }
      return feed.returnToLatest()
    }
    func select(_ state: ConversationShelf) {
      // Hiding a first-responder hosting view during updateNSView can
      // re-enter the outer SwiftUI graph. Apply the last selection in the
      // same AppKit layout pass, before drawing or accepting another click.
      currentModel = state.model
      pending = state
      needsLayout = true
    }
    override func layout() {
      super.layout()
      if let state = pending {
        pending = nil
        activate(state)
      }
      if let active = pages.last, active.frame != bounds { active.frame = bounds }
    }
    private func activate(_ state: ConversationShelf) {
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
  func updateNSView(_ v: Shelf, context: Context) { v.select(self) }
  func sizeThatFits(_ proposal: ProposedViewSize, nsView: Shelf, context: Context) -> CGSize? {
    proposal.replacingUnspecifiedDimensions(by: CGSize(width: 500, height: 380))
  }
}
