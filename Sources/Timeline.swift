import Combine
import os
import SwiftUI

#if LIVE
  @testable import TandemCore
#endif

// Pair nested phases in Instruments without logging paths, text, or IDs.
// The disabled path must not create a per-row interval object.
private enum FeedTrace {
  static let log = OSSignposter(subsystem: "local.tandem.viewer", category: .pointsOfInterest)
  static func begin(_ name: StaticString) -> OSSignpostIntervalState? {
    guard log.isEnabled else { return nil }
    return log.beginInterval(name, id: log.makeSignpostID())
  }
  static func end(_ name: StaticString, _ interval: OSSignpostIntervalState?) {
    if let interval { log.endInterval(name, interval) }
  }
}

private final class PageCanvas: NSView {
  override var isFlipped: Bool { true }

  // Blank space doesn't take focus. Only clear a selection in this feed.
  override func mouseDown(with event: NSEvent) {
    if let source = window?.firstResponder as? SelectionView, source.isDescendant(of: self) {
      source.clearReplySelection()
    }
    super.mouseDown(with: event)
  }
}

// The content scroll view is retained for the three most recent tabs. It
// mounts only visible rows plus a short runway in the direction of travel.
@MainActor final class FeedScroll: NSScrollView {
  struct Anchor {
    let id: String
    let offset: CGFloat
    // Row order usually survives remeasurement, streaming and tab eviction.
    // Never persist this hint. A prepend or correction can invalidate it.
    var indexHint: Int? = nil
    // Paging older turns usually leaves the suffix unchanged.
    var distanceFromEnd = 0
    // A replacement can start or end at the reader, not just straddle it.
    static let replacementLimit = 5
    var edgeCount = 0
    var opening: Int? = nil
    var ending: Int? = nil
    // In-memory hints belong to one tab. Never serialize adjacent messages.
    struct Neighbor {
      let id: String
      let offset: CGFloat
      let indexHint: Int
      let distanceFromEnd: Int
      let visible: Bool
      let sourceID: String?
    }
    typealias Match = (index: Int, item: Neighbor)
    var owner: UUID? = nil
    // A clamped disk restore must revalidate its original store entry on
    // another mount. Never treat it as an independent in-memory position.
    var bookmarkKey: String? = nil
    // Only populated for a potential replacement, eviction or clipped preview.
    var sourceID: String? = nil
    var wasTool = false
    var inspectingTool = false
    var promptID: String? = nil
    var neighbors: [Neighbor] = []
    fileprivate var line: ReadingLine?
  }
  private final class Mounted {
    var row: TimelineRow
    var index = -1
    var retainedPass = 0
    var reflow: (spot: ReadingSpot, offset: CGFloat)?
    let view: NSHostingView<TimelineRowView>
    var width: CGFloat
    init(_ row: TimelineRow, _ view: NSHostingView<TimelineRowView>, width: CGFloat) {
      self.width = width
      self.row = row
      self.view = view
    }
  }
  #if SCROLL_TEST
    private var probe = ScrollProbe()
    var allowOffscreenJumps = false
    var shortJumpActive: Bool { jumpClock != nil }
    var preparedParagraphLength: Int { paragraphBuffer?.preparedLength ?? 0 }
    private(set) var fullOffsetPasses = 0
    private(set) var searchScans = 0
    var afterSearchScan: (@MainActor () -> Void)?
    func waitForSeek() async { await seek?.value }
    var cachedSliceCount: Int { slices.count }
    var cachedHeightIDs: Set<String> { Set(heights.keys) }
    var hasQueuedOlder: Bool { queuedOlder != nil }
    var projectedPager: (loading: Bool, error: String)? {
      guard case .earlier(let loading, let error)? = rows.first?.content else { return nil }
      return (loading, error)
    }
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
    var probeCursor: ScrollProbe.Cursor { probe.cursor }
    func reportReturnProbe(from start: ScrollProbe.Cursor, to end: ScrollProbe.Cursor) {
      probe.reportReturn(from: start, to: end)
    }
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
        precondition(measuredRows.contains(i) == (heights[row.id] != nil), "measurement mismatch at row \(i)")
        expected += (heights[row.id] ?? row.estimate) + gap(row)
      }
      precondition(total == expected + footer)
    }
  #endif
  // Resolve neighbors on pointer down, never during layout or streaming.
  func selectionNeighbors(of source: SelectionView) -> [SelectionView] {
    guard let origin = mounted.values.first(where: { source.isDescendant(of: $0.view) }),
      case .reply(let line, _, _, _, _) = origin.row.content else { return [] }
    var runs = [(view: SelectionView, row: Int, pos: ReplyPosition)]()
    func collect(_ node: NSView, row: Int) {
      if node.isHidden { return }
      if let text = node as? SelectionView {
        if let pos = text.position { runs.append((text, row, pos)) }
        return
      }
      for child in node.subviews { collect(child, row: row) }
    }
    for entry in mounted.values {
      guard case .reply(let other, _, _, _, _) = entry.row.content,
        SourceText.identical(line.id, other.id) else { continue }
      collect(entry.view, row: entry.index)
    }
    runs.sort { ($0.row, $0.pos.section, $0.pos.line) < ($1.row, $1.pos.section, $1.pos.line) }
    guard let start = runs.firstIndex(where: { $0.view === source }) else { return [] }
    func joins(_ i: Int) -> Bool {
      let a = runs[i], b = runs[i + 1]
      if a.row == b.row {
        return a.pos.section == b.pos.section && b.pos.line - a.pos.line == b.pos.breaks
      }
      return b.row == a.row + 1 && a.pos.last && b.pos.section == 0 && b.pos.line == 0
    }
    var left = start, right = start
    while left > 0 && joins(left - 1) { left -= 1 }
    while right + 1 < runs.count && joins(right) { right += 1 }
    return runs[left...right].map(\.view)
  }

  private let canvas = PageCanvas()
  private let messageHover = MessageHover()
  private var hoverFocus: AnyCancellable?
  private var rows = [TimelineRow]()
  private var revealingTail = false
  private var tail: (index: Int, part: Int)?
  private typealias ToolPrefix = TimelineProjection.ToolPrefix
  private var toolPrefix: ToolPrefix?
  private var projectedUsers: Int?
  private var landingIndex: Int?
  // If a command keeps producing output after the reply starts, retain
  // the boundary *before* that run as well as the one after the reply.
  private var toolsBeforeTail: ToolPrefix?
  private(set) var toolUpdates = 0
  private var resizedRows = [Int]()
  private(set) var incrementalUpdates = 0
  #if STREAM_TEST
    private(set) var prependUpdates = 0
    private(set) var settledReplies = 0
    private(set) var insertedReplies = 0
    private(set) var batchedPrompts = 0
    private(set) var overlappingUpdates = 0
    private(set) var revisedReplies = 0
    private(set) var earlierOutputUpdates = 0
    var replyFooterIDs: [String] { rows.filter(\.showsReplyFooter).map(\.id) }
    var replyChangeIDs: [String] { rows.filter { $0.changes != nil }.map(\.id) }
    func mountedTime(_ id: String) -> (NSView, TurnTime)? {
      guard let entry = mounted[id], case .group(_, let turn?, _) = entry.row.content else { return nil }
      return (entry.view, TurnTime(chat: chat, turn: turn))
    }
    func matchesProjection(_ other: FeedScroll) -> Bool {
      rows.count == other.rows.count && zip(rows, other.rows).allSatisfy { a, b in
        a.id == b.id && a.matches(b)
      }
    }
    func projectedOffset(for id: String) -> CGFloat? {
      rows.firstIndex { $0.id == id }.map { offsets[$0] }
    }
    func projectedLive(_ id: String) -> Bool {
      guard let row = rows.first(where: { $0.id == id }), case .group(let group, _, _) = row.content
      else { return false }
      return group.live
    }
  #endif
  #if STREAM_TEST || SCROLL_TEST
    func renderedText(for id: String) -> String {
      rows.compactMap { row -> String? in
        guard case .reply(let line, _, let text, _, _) = row.content, line.id == id else { return nil }
        return text
      }.joined()
    }
  #endif
  private var heights = [String: CGFloat]()
  private var offsets = TimelineOffsets()
  // Only measured rows depend on the column width. Record ranges in
  // projection order, including cached heights restored from another tab.
  private var measuredRows = IndexSet()
  private var resizingWindow = false
  private var mounted = [String: Mounted]()
  private var layoutPass = 0
  // One inactive host per reply kind, scoped to this feed. Prefetch is the
  // only consumer, so a new root can settle before it reaches the viewport.
  private var spares = [TimelineRow.Reuse: NSHostingView<TimelineRowView>]()
  private var retiring = [NSView]()
  #if SCROLL_TEST
    private(set) var reused = 0
    var pendingRemoval: Int { retiring.count }
  #endif
  private var slices = [String: ReplySlices]()
  private var total: CGFloat = 0
  private var width: CGFloat = 0
  private var readingStyle = ReadingPreferences.shared.style
  private var styleObservation: AnyCancellable?
  private var layingOut = false
  private var committing = false
  private var pendingWork: TimelineWork = []
  private var needsLayoutPass = false
  private var layoutAnchor: Anchor?
  private(set) var deferredThrough: Int? {
    didSet {
      guard (oldValue == nil) != (deferredThrough == nil) else { return }
      if deferredThrough == nil {
        prepareAfterResize?.cancel()
        prepareAfterResize = nil
      }
      // One change per deferral boundary, never one per streaming update.
      latestState?.returnControl?.refreshPending()
    }
  }
  private var paragraphBuffer: ParagraphBuffer?
  private let paragraphPrefetch = ParagraphPrefetch()
  private var prepareAfterResize: Task<Void, Never>?
  private var resizeDeadline = ContinuousClock.now
  private var lastPrefetch: (index: Int, up: Bool)?
  #if STREAM_TEST
    private(set) var layoutPasses = 0
    private(set) var mergesDuringCommit = 0
    private(set) var preparationRequests = 0
    var hasPreparedParagraph: Bool { paragraphBuffer != nil }
    var tailTop: CGFloat? { tail.map { offsets[$0.index] } }
  #endif
  private var preparing: Task<Void, Never>?
  private let prefetchClock = DeltaClock()
  private var awaitingPrefetch = false
  private var prefetchFrame = PrefetchFrame()
  // Contiguous, measured rows around the viewport. A scroll within this
  // range needs only the clip view's native translation and thumb movement.
  private var ready = 0..<0
  private var viewport = CGSize.zero
  // Limit both the distance and the number of views for dense tool histories.
  private let reserve = 32
  private var waitingForIdle = false
  let scrollPriority = ScrollPriority()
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
  private(set) var footer: CGFloat = 0
  private var jumping: Int?
  private var report: ((Bool) -> Void)?
  private var pinned = true
  private var inspectedTool: (id: String, beforeExpansion: CGFloat?)?
  private var saved: Anchor?
  private var memoryPreview: Anchor? {
    didSet {
      if oldValue != nil && memoryPreview == nil { latestState?.returnControl?.refreshPending() }
    }
  }
  // One lookup for the current projection, including a miss. Always
  // reapply the current readable bounds to the original screen offset.
  private var previewLookup: (id: String, owner: UUID?, index: Int?, matches: [Anchor.Match])?
  fileprivate var remembered: Anchor? {
    if let mark = restorePosition { return mark.owner == chat.id ? mark : nil }
    if let memoryPreview { return memoryPreview }
    guard var mark = reading else { return nil }
    #if !LEGACY_BOOKMARKS && !LEGACY_READING_LINE
      if let key = storageKey { chat.readingStore?.resolveLine(key) }
    #endif
    if mark.line == nil { mark.line = readingLine(mark) }
    return preservingVisibleRows(mark, footer: footer)
  }
  private var restorePosition: Anchor? {
    didSet {
      if oldValue != nil && restorePosition == nil { latestState?.returnControl?.refreshPending() }
    }
  }
  private var historyPrefetch = HistoryPrefetch()
  private var queuedOlder: (session: String, cursor: String, distance: CGFloat)?
  private var seek: Task<Void, Never>?
  private var locateRequest: Timeline.FindRequest?
  fileprivate var findRevision = 0
  private var scannedPages = Set<String>()
  private var checkedPreview: Int?

  private var storageKey: String? {
    // ACP replay lines currently have process-local UUIDs.
    chat.codex && !chat.sessionID.isEmpty ? chat.engine.rawValue + "/" + chat.sessionID : nil
  }

  #if !LEGACY_BOOKMARKS && !LEGACY_READING_LINE
    // Share one weak provider across a scroll burst. Never walk the view
    // tree, compare a reply's contents or query TextKit on a wheel tick.
    private lazy var captureLine: ReadingStore.Capture = { [weak self] position in
      guard let self, let current = self.reading, position.offset == current.offset,
        SourceText.identical(current.id, position.row) else { return nil }
      return self.readingLine(current)
    }
  #endif

  private func persistReading() {
    #if !LEGACY_BOOKMARKS
      guard let store = chat.readingStore, !chat.ended, let key = storageKey else { return }
      let mark = reading
      #if !LEGACY_PROMPT
        if let mark, let user = mark.promptID {
          let local = !user.contains("/") || chat.promptReceipt?.surrogate == user
          store.set(.init(row: "m/" + user, offset: mark.offset), for: key, provisional: local)
          return
        }
      #endif
      #if !LEGACY_READING_LINE
        if let mark, mark.offset > 0, mark.id.hasPrefix("a/") {
          store.set(.init(row: mark.id, offset: mark.offset), for: key, capture: captureLine)
          return
        }
      #endif
      store.set(mark.map { .init(row: $0.id, offset: $0.offset) }, for: key)
    #endif
  }

  #if !LEGACY_BOOKMARKS
    private func canRepair(_ mark: Anchor) -> Bool {
      guard let key = storageKey, let store = chat.readingStore else { return false }
      #if LEGACY_PROMPT
        let old = store.position(key)
        let row = mark.id
      #else
        let old = store.position(key, includingProvisional: true)
        let row = mark.promptID.map { "m/" + $0 } ?? mark.id
      #endif
      guard let old, old.offset == mark.offset else { return false }
      #if !LEGACY_READING_LINE
        if let line = mark.line, old.line != line { return false }
      #endif
      return SourceText.identical(old.row, row)
    }
    private func currentBookmark(_ mark: Anchor) -> Bool {
      guard let key = storageKey, mark.bookmarkKey == key, let stored = chat.readingStore?.position(key)
      else { return false }
      #if !LEGACY_READING_LINE
        guard stored.line == mark.line else { return false }
      #endif
      return stored.offset == mark.offset && SourceText.identical(stored.row, mark.id)
    }
  #endif

  private func cancelSeek() {
    interruptJump()
    inspectedTool = nil
    queuedOlder = nil
    historyPrefetch.stop()
    seek?.cancel()
    seek = nil
    scannedPages.removeAll()
    checkedPreview = nil
    memoryPreview = nil
    previewLookup = nil
    restorePosition = nil
    locateRequest = nil
  }

  fileprivate func find(_ request: Timeline.FindRequest) {
    findRevision &+= 1
    cancelSeek()
    locateRequest = request
    startSeek()
  }

  // A preview or a transient connection state cannot establish that a
  // bookmark is missing. Resume on the next presentation, without polling.
  private var waitingForHistory: Bool {
    #if LEGACY_CORE
      return false
    #else
      return restorePosition != nil &&
        (!chat.ready || !chat.historyReady || chat.loadingOlder || chat.running || !chat.olderError.isEmpty)
    #endif
  }

  // The newest page stays pinned while we look for a bookmark. Allow
  // an explicit return to cancel that jump without changing follow mode.
  fileprivate var canCancelRestore: Bool {
    guard restorePosition != nil || memoryPreview != nil, !chat.ended, !chat.lines.isEmpty,
      chat.ready || chat.error.isEmpty else { return false }
    #if !LEGACY_CORE
      guard chat.olderError.isEmpty else { return false }
    #endif
    #if !LEGACY_BOOKMARKS
      if let mark = restorePosition { return currentBookmark(mark) }
    #endif
    return memoryPreview != nil
  }

  // Load earlier pages only while the owning conversation is visible. A
  // scroll, explicit return, hidden page or newer request wins immediately.
  private func startSeek() {
    if restorePosition != nil || memoryPreview != nil { latestState?.returnControl?.refreshPending() }
    guard (restorePosition != nil || locateRequest != nil), !waitingForHistory, seek == nil, !chat.ended,
      window != nil, !presentationHidden, latestState != nil,
      viewport.width > 0, viewport.height > 0 else { return }
    // A preview or an in-flight page can span many layout passes. Search
    // the actual lines once per revision, even if projection is deferred.
    // An empty page may finish without changing the revision.
    #if LEGACY_CORE
      let waitingRevision = chat.ready ? nil : stamp
    #else
      let waitingRevision = chat.ready && !chat.loadingOlder ? nil : chat.revision
    #endif
    if let waitingRevision, chat.error.isEmpty {
      guard locateRequest != nil, !chat.lines.isEmpty, checkedPreview != waitingRevision else { return }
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
        && !presentationHidden && latestState != nil
    }
    var searchRevision: Int {
      #if LEGACY_CORE
        return stamp
      #else
        return chat.revision
      #endif
    }
    var nearest: (id: String, byte: Int, hint: Int)?
    var prior: (first: String, count: Int, revision: Int)?
    var restarts = 0
    var recheckLast = false
    while current() {
      guard !waitingForHistory else { return }
      #if !LEGACY_BOOKMARKS
        if let mark = restorePosition, !currentBookmark(mark) { restorePosition = nil }
      #endif
      guard restorePosition != nil || locateRequest != nil else { return }
      if let request = locateRequest {
        let locator = request.locator
        // Older pages prepend messages. Avoid a quadratic rescan of every
        // loaded page; on a replacement or changed boundary search it all.
        let revision = searchRevision
        var lines = chat.lines[...]
        if recheckLast {
          recheckLast = false
          lines = lines.suffix(1)
        } else if let prior, prior.revision == revision, lines.count >= prior.count,
          lines[lines.count - prior.count].id == prior.first {
          lines = lines.prefix(lines.count - prior.count)
        } else {
          nearest = nil
        }
        prior = chat.lines.first.map { ($0.id, chat.lines.count, revision) }
        let scan = Task.detached(priority: .userInitiated) { [lines] () -> (index: Int?, preferredRange: NSRange?, byte: Int) in
          var fallback: (Int?, NSRange?, Int) = (nil, nil, 0)
          for i in lines.indices.reversed() {
            if Task.isCancelled { return (nil, nil, 0) }
            guard lines[i].kind != .tool, let hit = locator.match(lines[i].text),
              hit.preferred || fallback.0 == nil else { continue }
            // The excerpt or the query can cross a Markdown boundary.
            // Keep the position in the unsplit message, not just its ID.
            let text = lines[i].text
            let start = String.Index(utf16Offset: hit.range.location, in: text)
            let offset = text.utf8.distance(from: text.startIndex, to: start)
            if hit.preferred { return (i, hit.range, offset) }
            fallback = (i, nil, offset)
          }
          return fallback
        }
        let match = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
        #if SCROLL_TEST
          searchScans += 1
          let change = afterSearchScan
          afterSearchScan = nil
          change?()
        #endif
        guard current() else { return }
        let id = match.index.map { lines[$0].id }
        func show(_ id: String, at i: Int, appended: String? = nil) -> Bool {
          let verified = match.preferredRange.map { (appended ?? lines[i].text, $0) }
          return reveal(id, using: locator, byte: match.byte, hint: i, verified: verified)
        }
        if revision != searchRevision {
          // A preview or a same-ID answer may have changed while scanning.
          // Appends preserve earlier byte positions unless the previous
          // end now falls inside a grapheme. Recheck that case off main.
          #if !LEGACY_CORE && !LEGACY_STREAM
            if let i = match.index, let id, match.preferredRange != nil || chat.running || chat.historyCursor.isEmpty,
              let last = chat.lines.last, chat.textAppends.accepts(last.id, since: revision) {
              let bytes = last.text.utf8
              if last.id != id || bytes.index(bytes.startIndex, offsetBy: lines[i].text.utf8.count,
                limitedBy: bytes.endIndex)?.samePosition(in: last.text) != nil {
                // An append can complete a better excerpt. Give a fallback
                // one fresh read, narrowing it to the changed answer if
                // the earlier literal is known to survive in that answer.
                if match.preferredRange == nil && restarts == 0 {
                  recheckLast = last.id == id
                  nearest = nil
                  prior = nil
                  restarts += 1
                  continue
                }
                // This prefix survived the append. The mounted text may
                // already include the suffix when we verify its runs.
                if show(id, at: i, appended: last.id == id ? last.text : nil) { return }
              }
            }
          #endif
          // An unrelated tool can keep updating during every scan. Accept
          // an unchanged live hit only after checking its source at the hint.
          if chat.running, let i = match.index, let id, chat.lines.indices.contains(i),
            chat.lines[i].kind == lines[i].kind, SourceText.identical(chat.lines[i].id, id),
            SourceText.identical(chat.lines[i].text, lines[i].text),
            show(id, at: i) { return }
          nearest = nil
          prior = nil
          guard restarts < 2 else { break }
          restarts += 1
          continue
        }
        if let i = match.index, let id {
          if match.preferredRange != nil, show(id, at: i) { return }
          if nearest == nil { nearest = (id, match.byte, i) }
        }
        checkedPreview = revision
      }
      #if !LEGACY_CORE
        // Preview data may arrive before the connection is ready. Wait for
        // the subsequent model update rather than throwing away a bookmark.
        if !chat.ready || chat.loadingOlder {
          if chat.error.isEmpty { return }
          break
        }
        let cursor = chat.historyCursor
        guard !cursor.isEmpty, chat.codex, chat.historyReady, !chat.running, chat.olderError.isEmpty,
          scannedPages.count < 64, !scannedPages.contains(cursor) else { break }
        #if LEGACY_REPLY_BATCH
          // Older live hosts returned Void. Keep an explicit Bool when
          // available, otherwise require the cursor to have progressed.
          let outcome = await chat.older() as Any
          let accepted = outcome as? Bool ?? (chat.ready && chat.olderError.isEmpty && chat.historyCursor != cursor)
        #else
          let accepted = await chat.older()
        #endif
        guard current() else { return }
        guard accepted else {
          // Leave the cursor eligible for a later snapshot, never spin here.
          if restorePosition != nil { return }
          if let previous = prior, previous.revision != searchRevision {
            nearest = nil
            prior = nil
            if restarts < 2 && chat.ready && chat.olderError.isEmpty {
              restarts += 1
              continue
            }
          }
          break
        }
        // Only the page we just accepted may extend the already scanned
        // suffix. A later edit, even with the same IDs, requires a new scan.
        if let previous = prior, searchRevision == previous.revision &+ 1,
          chat.lines.count > previous.count {
          prior?.revision = searchRevision
        }
        scannedPages.insert(cursor)
        submit(.content)
        guard chat.historyCursor != cursor else { break }
        await Task.yield()
      #else
        break
      #endif
    }
    guard current(), !waitingForHistory else { return }
    if let nearest, let request = locateRequest,
      reveal(nearest.id, using: request.locator, byte: nearest.byte, hint: nearest.hint) { return }
    let failed = locateRequest?.failed
    #if !LEGACY_BOOKMARKS && !LEGACY_CORE
      if let mark = restorePosition, currentBookmark(mark), chat.ready && chat.historyCursor.isEmpty,
        let key = storageKey {
        chat.readingStore?.set(nil, for: key)
      }
    #endif
    cancelSeek()
    #if !LEGACY_SHARED_ARRIVAL
      if chat.workspace?.workspaceIsFront == true { acknowledgeSharedArrival() }
    #endif
    failed?()
  }
  // A message may contain identical code fences. Use the exact row and
  // rendered run, even after a cached page was evicted and rebuilt.
  fileprivate struct ReplySelection {
    let row: String
    let run: Int
    let bookmark: SelectionView.Bookmark
  }
  private func selectionRuns(in host: NSView) -> [SelectionView] {
    var runs = [SelectionView]()
    func visit(_ node: NSView) {
      if let text = node as? SelectionView { runs.append(text); return }
      for child in node.subviews where !child.isHidden { visit(child) }
    }
    visit(host)
    return runs
  }
  fileprivate func captureSelection(_ view: SelectionView) -> ReplySelection? {
    guard let entry = mounted.values.first(where: { view.isDescendant(of: $0.view) }),
      case .reply = entry.row.content, let bookmark = view.bookmark(),
      let run = selectionRuns(in: entry.view).firstIndex(of: view) else { return nil }
    return ReplySelection(row: entry.row.id, run: run, bookmark: bookmark)
  }
  fileprivate func restoreSelection(_ saved: ReplySelection) -> Bool {
    guard !presentationHidden, let entry = mounted[saved.row],
      SourceText.identical(entry.row.id, saved.row), case .reply = entry.row.content,
      entry.view.frame.intersects(contentView.bounds) else { return false }
    let runs = selectionRuns(in: entry.view)
    return runs.indices.contains(saved.run) && runs[saved.run].restore(saved.bookmark)
  }
  fileprivate func findSelection(_ view: SelectionView) -> TranscriptMatches.Selection? {
    let range = view.selectedRange()
    // Non-clipping AppKit views can inherit the viewport as visibleRect
    // even when all of their own glyphs have scrolled out of it.
    guard !view.hasExtendedSelection, !presentationHidden, !view.isHiddenOrHasHiddenAncestor,
      view.visibleRect.intersects(view.bounds),
      view.selectedRanges.count == 1, (1...4096).contains(range.length), range.location != NSNotFound,
      NSMaxRange(range) <= view.string.utf16.count,
      let entry = mounted.values.first(where: { view.isDescendant(of: $0.view) }),
      case .reply(let line, _, let piece, _, _) = entry.row.content else { return nil }
    let term = view.quotedText(in: range).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty, term.utf8.count <= 4096, !term.contains(where: \.isNewline) else { return nil }
    // Prefer the selected occurrence in a plain paragraph or code fence.
    // Formatted selections can still seed Find without borrowing an offset.
    var offset: Int?
    let literal = (view.string as NSString).range(of: term, options: .literal, range: range)
    if literal.location != NSNotFound, sameRun(view.string, as: piece) {
      offset = literal.location
    } else if literal.location != NSNotFound, view.isCode, let start = fencedStart(view.string, in: piece) {
      offset = start + literal.location
    } else if literal.location != NSNotFound, piece.utf8.count <= 131_072 {
      let runs = selectionRuns(in: entry.view)
      if let selected = runs.firstIndex(of: view) {
        offset = TranscriptMatches.sourceRange(literal, row: selected, source: piece, runs: runs.map(\.string))?.location
      }
    }
    if let parts = slices[line.id]?.pieces, let i = entry.row.id.split(separator: "/").last.flatMap({ Int($0) }),
      parts.indices.contains(i), let local = offset {
      offset = parts.prefix(i).reduce(local) { $0 + $1.utf16.count }
    }
    return .init(term: term, id: line.id, offset: offset)
  }

  fileprivate func reveal(_ hit: TranscriptMatches.Hit, query: String) -> Bool {
    guard !presentationHidden, window != nil, latestState != nil, !chat.ended, !query.isEmpty,
      chat.lines.indices.contains(hit.row) else { return false }
    let line = chat.lines[hit.row]
    guard line.kind != .tool, SourceText.identical(line.id, hit.id),
      let byte = hit.byteOffset(in: line.text, query: query) else { return false }
    cancelSeek()
    return reveal(hit.id, using: TranscriptLocator(query), byte: byte, hint: hit.row,
      verified: (line.text, hit.range), localFind: true)
  }

  #if !LEGACY_SHARED_ARRIVAL
    private var sharedFocus: AnyCancellable?
    private var checkingArrival = false

    // A temporarily pinned preview is not a decision to follow the tail.
    // Wait for the owning feed to catch up before consuming its marker.
    private func acknowledgeSharedArrival() {
      guard pinned, let id = chat.sharedArrival, !committing, !chat.ended,
        !presentationHidden, window != nil, latestState?.returnControl?.scroll === self,
        chat.workspace?.chat === chat, restorePosition == nil, memoryPreview == nil,
        saved == nil, locateRequest == nil, stamp == chat.revision, !ready.isEmpty,
        y >= maximum - 3, let row = chat.lines.last(where: { SourceText.identical($0.id, id) }),
        !row.text.isEmpty || !row.photos.isEmpty else { return }
      chat.clearSharedArrival()
    }

    private func checkSharedArrivalAfterLayout() {
      guard pinned, !checkingArrival, chat.sharedArrival != nil, !presentationHidden,
        restorePosition == nil, memoryPreview == nil, locateRequest == nil,
        chat.workspace?.workspaceIsFront == true else { return }
      checkingArrival = true
      // A refresh can finish after activation, inside updateNSView.
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.checkingArrival = false
        if self.chat.workspace?.workspaceIsFront == true { self.acknowledgeSharedArrival() }
      }
    }

    func revealSharedArrival(_ id: String) {
      guard window != nil, !presentationHidden, !committing, !chat.ended,
        latestState?.returnControl?.scroll === self, chat.workspace?.chat === chat,
        let current = chat.sharedArrival, SourceText.identical(current, id) else { return }
      guard let index = chat.lines.lastIndex(where: { SourceText.identical($0.id, id) }),
        chat.lines[index].kind != .tool else { chat.clearSharedArrival(); return }
      // A deliberate jump supersedes a pending search or bookmark. The
      // marker's arrival alone never moves the viewport or first responder.
      findRevision &+= 1
      cancelSeek()
      if chat.lines[index].kind == .agent && chat.lines[index].text.isEmpty { chat.flushText() }
      if reveal(id, using: nil, byte: 0, hint: index) { chat.clearSharedArrival() }
    }
  #endif

  private func reveal(_ match: String, using locator: TranscriptLocator?, byte: Int, hint: Int,
    verified: (text: String, range: NSRange)? = nil, localFind: Bool = false) -> Bool {
    // A search can target a Markdown piece added while the reader was
    // above the stream. Catch up only for a hit in that last message.
    #if !LEGACY_CORE
      let scanned = chat.revision
    #endif
    revealingTail = chat.lines.last?.id == match
    submit(.content)
    revealingTail = false
    let parts = slices[match]?.pieces
    var piece = 0, remaining = byte
    if let parts, parts.count > 1 {
      for part in parts.dropLast() {
        if remaining < part.utf8.count { break }
        remaining -= part.utf8.count
        piece += 1
      }
    }
    let reply = "a/\(match)/\(piece)"
    func matches(_ i: Int) -> Bool {
      switch rows[i].content {
      case .reply(let line, _, _, _, _): return line.id == match && rows[i].id == reply
      case .group(let group, _, _): return group.id == match
      case .browserCompletion: return rows[i].id == "ui/" + match
      default: return false
      }
    }
    // A raw index is only a hint. The pager, tool groups, generated
    // images and preceding Markdown pieces can all move the projected row.
    let fromEnd = rows.count - (chat.lines.count - hint)
    let index: Int
    if rows.indices.contains(hint), matches(hint) { index = hint }
    else if rows.indices.contains(fromEnd), matches(fromEnd) { index = fromEnd }
    else if let found = rows.indices.first(where: matches) { index = found }
    else {
      // A search result may refer to commentary inside a folded turn.
      guard !committing, let slash = match.firstIndex(of: "/") else { return false }
      let turn = match[..<slash]
      let hidden = rows.compactMap { row -> String? in
        if case .work(let key, false) = row.content, key == turn { return row.id }
        return nil
      }
      guard !hidden.isEmpty else { return false }
      let memory = Timeline.memory(chat.id)
      for id in hidden { memory.workDisclosure[id] = true }
      refreshDisclosure()
      guard let found = rows.indices.first(where: matches) else { return false }
      index = found
    }
    let id = rows[index].id
    // The detached hit was checked against this revision before reveal.
    // Only translate within the same published projection. A synchronous
    // layout callback can replace it before we reach the mounted view.
    var projected = false
    #if !LEGACY_CORE
      if let parts, parts.count > 1, verified != nil, stamp == scanned, !committing,
        case .reply(let line, _, _, _, _) = rows[index].content {
        projected = SourceText.identical(line.id, match)
      }
    #endif
    locateRequest = nil
    scannedPages.removeAll()
    if localFind || locator == nil { returnMomentum.jump(at: CACurrentMediaTime()) }
    pinned = false
    (superview as? FeedContainer)?.accessory.dismiss()
    // Resolve a warm hit in place. Moving to the top of a tall code block
    // first would evict the very rows needed to reach a nearby occurrence.
    var mark = Anchor(id: id, offset: -84, indexHint: index)
    let warm = !committing && ready.contains(index) && mounted[id] != nil && canAnimateJump
    if !warm {
      saved = mark
      submit(.viewport)
    }
    var indicator: FindGlyph?
    // A single Markdown piece can be thousands of lines tall. Refine the
    // vertical offset from TextKit without changing selection or first responder.
    if let locator, let host = mounted[id]?.view, localFind || host.frame.height > viewport.height - footer - 84 {
      host.layoutSubtreeIfNeeded()
      let local: (text: String, range: NSRange)?
      if let verified, let parts, parts.count > 1 {
        #if !LEGACY_CORE
          projected = projected && stamp == scanned && chat.revision == scanned
        #endif
        local = projected ? pieceMatch(parts[piece], byte: remaining, length: verified.range.length) : nil
      } else { local = verified }
      if let hit = glyph(in: host, using: locator, verified: local, localFind: localFind) {
        let top = warm ? min(maximum, max(0, host.frame.minY + mark.offset)) : y
        if hit.top > top + viewport.height - footer - 32 || hit.top < top + 62 {
          mark = Anchor(id: id, offset: hit.top - host.frame.minY - 100, indexHint: index)
        }
        if localFind { indicator = hit }
      }
    }
    if warm, let entry = mounted[id] {
      let destination = min(maximum, max(0, entry.view.frame.minY + mark.offset))
      let distance = destination - y
      if abs(distance) >= 12, abs(distance) <= viewport.height, preparedForJump(to: destination) {
        let clock = DeltaClock()
        clock.bind(self)
        jumpClock = clock
        let jump = ShortJump(mark: mark, indicator: indicator, arrival: locator == nil, row: entry.row,
          distance: distance, duration: 0.12 + 0.10 * abs(distance) / viewport.height)
        scheduleJump(jump)
        notify()
        return true
      }
    }
    if warm || mark.offset != -84 {
      saved = mark
      submit(.viewport)
    }
    finishReveal(id: id, indicator: indicator, arrival: locator == nil)
    return true
  }

  private func finishReveal(id: String, indicator: FindGlyph?, arrival: Bool) {
    if let hit = indicator, let host = mounted[id]?.view, hit.view.isDescendant(of: host),
      hit.view.window === window, !hit.view.isHiddenOrHasHiddenAncestor,
      NSMaxRange(hit.range) <= (hit.view.string as NSString).length {
      revealHorizontally(hit)
      hit.view.showFindIndicator(for: hit.range)
    }
    if arrival {
      if let entry = mounted[id] { reveal(entry) }
      if maximum - y < 0.5 { pinned = true }
    }
    notify()
    persistReading()
  }

  private var jumpClock: DeltaClock?
  private var movingClip = false
  private struct ShortJump {
    let mark: Anchor
    let indicator: FindGlyph?
    let arrival: Bool
    let row: TimelineRow
    let distance: CGFloat
    let duration: TimeInterval
    let began = CACurrentMediaTime()
  }

  private var canAnimateJump: Bool {
    guard !resizingWindow, !inLiveResize, viewport == contentView.bounds.size,
      !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
      !NSWorkspace.shared.isVoiceOverEnabled else { return false }
    #if SCROLL_TEST
      if allowOffscreenJumps { return true }
    #endif
    return window?.occlusionState.contains(.visible) == true
  }

  private func preparedForJump(to top: CGFloat) -> Bool {
    ready.contains(index(at: top)) && ready.contains(index(at: top + viewport.height))
  }

  private func interruptJump() {
    guard let clock = jumpClock else { return }
    jumpClock = nil
    clock.cancel()
    clock.bind(nil)
    persistReading()
  }

  // Only translate an already mounted viewport. Never synthesize wheel
  // events, invalidate a find scan or record intermediate positions on disk.
  private func scheduleJump(_ jump: ShortJump) {
    jumpClock?.schedule(suspended: false) { [weak self] _ in
      guard let self else { return }
      let id = jump.mark.id
      guard !self.presentationHidden, !self.pinned, !self.chat.ended, self.window != nil,
        let entry = self.mounted[id], SourceText.identical(entry.row.id, id) else {
        self.interruptJump()
        return
      }
      // A measurement above us moves both endpoints by the same amount.
      let target = min(self.maximum, max(0, entry.view.frame.minY + jump.mark.offset))
      let t = (CACurrentMediaTime() - jump.began) / jump.duration
      if t < 1, self.canAnimateJump, self.preparedForJump(to: target) {
        let remaining = (1 - t) * (1 - t) * (1 + 2 * t)
        self.movingClip = true
        self.contentView.scroll(to: NSPoint(x: 0, y: target - jump.distance * remaining))
        self.lastY = self.y
        self.movingClip = false
        self.onMetrics?(self.y, self.maximum, self.viewport.height)
        self.scheduleJump(jump)
        return
      }
      self.jumpClock?.bind(nil)
      self.jumpClock = nil
      self.saved = jump.mark
      self.submit(.viewport)
      let indicator = entry.row.matches(jump.row) ? jump.indicator : nil
      self.finishReveal(id: id, indicator: indicator, arrival: jump.arrival)
    }
  }

  private typealias FindGlyph = (view: NSTextView, range: NSRange, rect: NSRect, top: CGFloat)

  // A wide table or code block owns a second scroll view. The find
  // indicator draws only visible glyphs. Keep the feed's vertical anchor.
  private func revealHorizontally(_ hit: FindGlyph) {
    guard let scroll = hit.view.enclosingScrollView, scroll !== self else { return }
    let clip = scroll.contentView
    let visible = clip.bounds, document = clip.documentRect
    guard visible.width > 0, document.width > visible.width else { return }
    let target = clip.convert(hit.rect, from: hit.view)
    guard target.minX < visible.minX || target.maxX > visible.maxX else { return }
    let left = target.minX - max(0, (visible.width - target.width) / 2)
    let x = min(document.maxX - visible.width, max(document.minX, left))
    clip.scroll(to: NSPoint(x: x, y: visible.minY))
    scroll.reflectScrolledClipView(clip)
  }

  private func glyph(in node: NSView, using locator: TranscriptLocator,
    verified: (text: String, range: NSRange)?, localFind: Bool) -> FindGlyph? {
    func position(_ text: NSTextView, _ range: NSRange) -> FindGlyph? {
      guard let manager = text.layoutManager, let container = text.textContainer else { return nil }
      let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
      let rect = manager.boundingRect(forGlyphRange: glyphs, in: container)
        .offsetBy(dx: text.textContainerOrigin.x, dy: text.textContainerOrigin.y)
      return rect.isEmpty ? nil : (text, range, rect, text.convert(rect, to: canvas).minY)
    }

    // One piece can contain many independent paragraphs, lists and fences.
    // Keep the first usable literal only until an excerpt actually matches.
    var fallback: FindGlyph?
    var runs = 0
    var rendered = [NSTextView]()
    func visit(_ view: NSView) -> FindGlyph? {
      if let text = view as? NSTextView, text is SelectionView || (localFind && !text.isEditable) {
        runs += 1
        let value = text.string
        if let verified, sameRun(value, as: verified.text) {
          // The detached scan used this exact encoding. Never transfer
          // offsets to stripped Markdown, slices or another spelling.
          if let y = position(text, verified.range) { return y }
        } else if (text as? SelectionView)?.isCode == true, let verified,
          let local = fencedRange(value, from: verified) {
          if let y = position(text, local) { return y }
        } else if localFind {
          rendered.append(text)
        } else if let hit = locator.match(value) {
          if hit.preferred {
            if let y = position(text, hit.range) { return y }
          } else if fallback == nil {
            fallback = position(text, hit.range)
          }
        }
      }
      for child in view.subviews where !child.isHidden {
        if let y = visit(child) { return y }
      }
      return nil
    }
    if let y = visit(node) { return y }
    if localFind, let verified, let hit = TranscriptMatches.renderedHit(verified.range,
      query: locator.query, source: verified.text, runs: rendered.map(\.string)) {
      return position(rendered[hit.row], hit.range)
    }
    guard runs > 1, fallback != nil, let verified,
      let (text, span) = literalRun(in: node, source: verified.text, matching: { _, run in
        NSLocationInRange(verified.range.location, run) && NSMaxRange(verified.range) <= NSMaxRange(run)
      }) else { return fallback }
    let range = NSRange(location: verified.range.location - span.location, length: verified.range.length)
    return position(text, range) ?? fallback
  }

  // Resolve an excerpt only if the entire visible
  // sequence matches the source literally, apart from CR/LF separators.
  private func literalRun(in node: NSView, source: String, matching: (SelectionView, NSRange) -> Bool)
    -> (SelectionView, NSRange)? {
    let raw = source as NSString
    var offset = 0
    var target: (SelectionView, NSRange)?
    func skipBreaks() {
      while offset < raw.length {
        let c = raw.character(at: offset)
        if c != 10 && c != 13 { break }
        offset += 1
      }
    }
    func align(_ view: NSView) -> Bool {
      if let text = view as? SelectionView {
        let start = offset
        skipBreaks()
        let value = text.string
        let length = (value as NSString).length
        let span = NSRange(location: offset, length: length)
        guard (start == 0 || start != offset), length <= raw.length - offset,
          raw.compare(value, options: .literal, range: span) == .orderedSame else { return false }
        if matching(text, span) { target = (text, span) }
        offset += length
      }
      for child in view.subviews where !child.isHidden {
        if !align(child) { return false }
      }
      return true
    }
    guard align(node) else { return nil }
    skipBreaks()
    return offset == raw.length ? target : nil
  }

  // The scan covers the whole reply, but a tall host renders one piece.
  // A query crossing the end of the piece cannot use its local range.
  private func pieceMatch(_ part: String, byte: Int, length: Int) -> (text: String, range: NSRange)? {
    let bytes = part.utf8
    guard byte >= 0, byte < bytes.count, length > 0,
      let hit = bytes.index(bytes.startIndex, offsetBy: byte).samePosition(in: part.unicodeScalars)
    else { return nil }
    let offset = hit.utf16Offset(in: part)
    guard offset <= part.utf16.count - length else { return nil }
    return (part, NSRange(location: offset, length: length))
  }

  private func sameRun(_ value: String, as raw: String) -> Bool {
    if raw.isContiguousUTF8, value.isContiguousUTF8 {
      return SourceText.identical(value, raw)
    }
    return value.utf16.count == raw.utf16.count && sameUnits(value, in: raw, at: 0)
  }

  // A bridged text storage may not expose contiguous UTF-8. Compare its
  // original UTF-16 units in fixed space, without normalizing or copying a
  // whole long reply to a second encoding on the main actor.
  private func sameUnits(_ value: String, in source: String, at start: Int) -> Bool {
    let raw = source as NSString, run = value as NSString
    let length = run.length
    guard start >= 0, length <= raw.length - start else { return false }
    let capacity = 1024
    return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: capacity * 2) { buffer in
      guard let a = buffer.baseAddress else { return false }
      let b = a + capacity
      // Stream corrections often change only the end of an otherwise
      // identical reply. Check both ends before traversing the middle.
      var first = 0, end = length, fromStart = true
      while first < end {
        let n = min(capacity, end - first)
        let i = fromStart ? first : end - n
        raw.getCharacters(a, range: NSRange(location: start + i, length: n))
        run.getCharacters(b, range: NSRange(location: i, length: n))
        if memcmp(a, b, n * MemoryLayout<UInt16>.stride) != 0 { return false }
        if fromStart { first += n } else { end -= n }
        fromStart.toggle()
      }
      return true
    }
  }

  // Reuse a verified message range only for a single matching code body.
  // Inspect a bounded opening and closing wrapper, never parse the entire
  // Markdown document or search for another occurrence of the same code.
  private func fencedRange(_ value: String, from verified: (text: String, range: NSRange)) -> NSRange? {
    guard let start = fencedStart(value, in: verified.text, containing: verified.range) else { return nil }
    return NSRange(location: verified.range.location - start, length: verified.range.length)
  }

  private func fencedStart(_ value: String, in source: String, containing range: NSRange? = nil) -> Int? {
    #if LEGACY_FENCE_BOUNDARY
      return nil
    #else
      let length = value.utf16.count
      let extra = source.utf16.count - length
      guard length > 0, (4...1024).contains(extra) else { return nil }
      let prefix = String(decoding: source.utf16.prefix(extra), as: UTF16.self)
      var fence = ReplyFence()
      var cursor = prefix.startIndex
      while !fence.open {
        guard let end = prefix[cursor...].firstIndex(where: \.isNewline) else { return nil }
        _ = fence.consume(prefix[cursor..<end])
        cursor = prefix.index(after: end)
      }
      let header = prefix[..<cursor]
      let start = header.utf16.count
      if let range, range.location < start || NSMaxRange(range) > start + length { return nil }
      let suffix = String(decoding: source.utf16.suffix(extra - start), as: UTF16.self)
      if !suffix.isEmpty {
        guard suffix.first?.isNewline == true else { return nil }
        let rest = suffix.dropFirst()
        if !rest.isEmpty {
          let end = rest.firstIndex(where: \.isNewline) ?? rest.endIndex
          guard fence.consume(rest[..<end]) != nil, !fence.open,
            rest[end...].allSatisfy(\.isNewline) else { return nil }
        }
      }
      if source.isContiguousUTF8, value.isContiguousUTF8 {
        let skip = header.utf8.count
        guard source.utf8.count == skip + value.utf8.count + suffix.utf8.count else { return nil }
        var raw = source, body = value
        let same = raw.withUTF8 { bytes in
          body.withUTF8 { rendered in
            guard let a = bytes.baseAddress, let b = rendered.baseAddress else { return false }
            return memcmp(a + skip, b, rendered.count) == 0
          }
        }
        guard same else { return nil }
      } else if !sameUnits(value, in: source, at: start) {
        return nil
      }
      return start
    #endif
  }

  let chat: Chat
  // orderOut and miniaturize leave the view hierarchy attached. Use the
  // same presentation guards as cached tabs, without hiding the editor or
  // forcing AppKit to abandon its first responder and text selection.
  private var suspended = false
  private var presentationHidden: Bool { suspended || isHiddenOrHasHiddenAncestor }
  #if !LEGACY_SUSPENSION
    private var workspaceVisibility: AnyCancellable?
  #endif
  var reading: Anchor? { pinned ? nil : saved ?? anchor() }
  var visibleIDs: [String] {
    mounted.compactMap { $0.value.view.frame.intersects(contentView.bounds) ? $0.key : nil }
  }
  var maximum: CGFloat { max(0, total - contentView.bounds.height) }
  var y: CGFloat { contentView.bounds.minY }
  init(_ chat: Chat, saved: Anchor?) {
    self.chat = chat
    self.saved = saved?.owner == chat.id && saved?.bookmarkKey == nil ? saved : nil
    let memo = Timeline.memory(chat.id)
    if memo.width > 0, memo.readingStyle == readingStyle {
      width = memo.width
      heights = memo.heights
    }
    pinned = self.saved == nil
    if let mark = self.saved, mark.inspectingTool { inspectedTool = (mark.id, nil) }
    super.init(frame: .zero)
    identifier = NSUserInterfaceItemIdentifier("Tandem.Transcript")
    styleObservation = ReadingPreferences.shared.$style.dropFirst()
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in self?.submit(.viewport) }
    #if !LEGACY_BOOKMARKS
      if self.saved == nil, let key = storageKey, let position = chat.readingStore?.position(key) {
        if let saved, saved.owner == chat.id, currentBookmark(saved) {
          restorePosition = saved
        } else {
          restorePosition = Anchor(id: position.row, offset: position.offset, bookmarkKey: key)
          #if !LEGACY_READING_LINE
            restorePosition?.line = position.line
          #endif
        }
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
    #if !LEGACY_SUSPENSION
      #if !LEGACY_SHARED_ARRIVAL
        // Switching apps need not hide, re-layout or update the feed.
        sharedFocus = chat.workspace?.didReadChat.sink { [weak self] active in
          guard let self, self.chat === active else { return }
          self.acknowledgeSharedArrival()
        }
      #endif
      workspaceVisibility = chat.workspace?.$workspaceSuspended.sink { [weak self] pause in
        guard let self, self.suspended != pause else { return }
        self.suspended = pause
        if pause {
          (self.superview as? FeedContainer)?.accessory.dismiss()
          self.releasePresentation(preservingFind: true)
        } else if self.window != nil {
          self.resumeDisplay()
        }
      }
    #endif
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
  private func canRecycle(_ host: NSView) -> Bool {
    func ownsInteraction(_ node: NSView) -> Bool {
      if node is NSScrollView { return true }
      if let text = node as? SelectionView, text.participatesInDrag { return true }
      if let view = node as? NSTextView, view.selectedRange().length > 0 { return true }
      return node.subviews.contains(where: ownsInteraction)
    }
    return (window?.firstResponder as? NSView)?.isDescendant(of: host) != true
      && !ownsInteraction(host)
  }

  // During a disjoint scroll, reuse the outgoing viewport in place.
  // Don't move interactive state, streaming paragraphs or attachment views.
  private enum JumpKind { case question, answer }
  private var jumpHosts = [JumpKind: [String]]()

  private func jumpKind(_ row: TimelineRow) -> JumpKind? {
    switch row.content {
    case .group(let group, _, false):
      guard let line = group.rows.first, line.kind == .user, line.photos.isEmpty,
        !line.text.isEmpty, line.text.utf8.count <= 4096 else { return nil }
      return .question
    case .reply(let line, _, let text, true, false):
      guard line.photos.isEmpty, !text.isEmpty, text.utf8.count <= 4096,
        !text.utf8.contains(10), !text.utf8.contains(13),
        row.reuse == .prose else { return nil }
      return .answer
    default: return nil
    }
  }

  private func prepareJump(to target: Int) {
    guard !ready.isEmpty, !ready.contains(target), rows.indices.contains(target),
      ready.upperBound <= offsets.count, window?.attachedSheet == nil else { return }
    // Outside the two-screen reversal margin, even after filling the
    // destination viewport. Only inspect the already prepared range.
    let edge = target < ready.lowerBound ? ready.lowerBound : ready.upperBound - 1
    guard abs(offsets[edge] - offsets[target]) > viewport.height * 3,
      !NSWorkspace.shared.isVoiceOverEnabled else { return }
    for i in ready {
      let id = rows[i].id
      guard let entry = mounted[id], entry.index == i, entry.width == width,
        let kind = jumpKind(entry.row) else { continue }
      jumpHosts[kind, default: []].append(id)
    }
  }

  private func takeJumpHost(for row: TimelineRow) -> NSHostingView<TimelineRowView>? {
    guard !jumpHosts.isEmpty, let kind = jumpKind(row) else { return nil }
    while let id = jumpHosts[kind]?.popLast() {
      guard let old = mounted[id], canRecycle(old.view) else { continue }
      mounted.removeValue(forKey: id)
      return old.view
    }
    return nil
  }

  private func retire(_ entry: Mounted) {
    let host = entry.view
    guard entry.width == width, let kind = entry.row.reuse,
      !NSWorkspace.shared.isVoiceOverEnabled,
      canRecycle(host)
    else { host.removeFromSuperview(); return }
    // Keep the hosting graph attached, but outside hit testing, visible
    // geometry and accessibility. Never move a selection to another row.
    host.isHidden = true
    host.setFrameOrigin(NSPoint(x: -host.frame.width - 1, y: 0))
    spares.updateValue(host, forKey: kind)?.removeFromSuperview()
  }
  private func releasePresentation(preservingFind: Bool = false) {
    interruptJump()
    messageHover.clear()
    findRevision &+= 1
    queuedOlder = nil
    historyPrefetch.stop()
    returnMomentum = ReturnMomentum()
    seek?.cancel()
    seek = nil
    if preservingFind {
      checkedPreview = nil
    } else {
      locateRequest = nil
      if restorePosition == nil { scannedPages.removeAll() }
    }
    discardParagraph()
    discardSpares()
    resizingWindow = false
    RichReply.cancelPrefetch(for: self)
    paragraphPrefetch.reset()
    #if !LEGACY_FRAME
      chat.clearStreamingView(self)
    #endif
    preparing?.cancel()
    preparing = nil
    prefetchClock.cancel()
    prefetchClock.bind(nil)
    awaitingPrefetch = false
    prefetchFrame = PrefetchFrame()
    lastPrefetch = nil
  }
  private func discardParagraph(resizing: Bool = false) {
    guard paragraphBuffer != nil || prepareAfterResize != nil else { return }
    paragraphBuffer?.cancel()
    paragraphBuffer = nil
    guard resizing, deferredThrough != nil else {
      prepareAfterResize?.cancel()
      prepareAfterResize = nil
      return
    }
    // A paused stream might not publish again before the reader returns.
    // Wait for a stable column, then recheck the latest projection. Reuse
    // one timer across the drag, without holding any old text or geometry.
    resizeDeadline = .now.advanced(by: .milliseconds(120))
    guard prepareAfterResize == nil else { return }
    prepareAfterResize = Task { [weak self] in
      while let deadline = self?.resizeDeadline {
        do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
        guard !Task.isCancelled, let self else { return }
        if self.resizeDeadline > .now { continue }
        self.prepareAfterResize = nil
        if self.deferredThrough != nil, self.window != nil { self.submit(.content) }
        return
      }
    }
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
      memo.readingStyle = readingStyle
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
    hoverFocus = window.map { window in
      NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification, object: window)
        .sink { [weak self] _ in self?.messageHover.clear() }
    }
    if window != nil && !presentationHidden {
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
    guard !presentationHidden else { return }
    revealReply(restoring: true)
    bindClock()
    if !pendingSizes.isEmpty { submit(.measurement) }
    defer {
      // AppKit can finish resizing a hidden window without another layout
      // on reveal. Content or measurements may already have caught up.
      if latestState != nil, !rows.isEmpty, ready.isEmpty || viewport != contentView.bounds.size
        || StreamViewport.readingDistance(from: lastY, to: y, maximum: maximum) > 0.5
        || readingStyle != ReadingPreferences.shared.style {
        submit(.viewport)
      }
      prepareNearby()
      startSeek()
      #if !LEGACY_SHARED_ARRIVAL
        checkSharedArrivalAfterLayout()
      #endif
    }
    if let state = latestState, let report {
      let phase = ReplyState.current(chat, fallback: state.phase)
      let pending = chat.running && chat.promptID.isEmpty && chat.activeTurn.isEmpty ? state.pending : nil
      #if !LEGACY_CORE
        guard
          stamp != chat.revision || currentPhase != phase || preview != pending?.row.id
            || jumping != state.jump || arriving != state.arriving
            || footer != state.footer || settlingPreview
            || !samePager
        else { return }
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
    guard !presentationHidden else { return }
    submit(.content)
    revealReply()
  }

  // Consume an insertion once, even if offscreen. Wait for an empty
  // start event to get its first text. Restored tabs start settled.
  private var shownInsertion: Int?
  private func revealReply(restoring: Bool = false) {
    #if !LEGACY_STREAM && !LEGACY_CORE && !LEGACY_REPLY_BATCH
      let inserted = chat.insertedReplyRevision
      guard shownInsertion != inserted else { return }
      if !restoring, shownInsertion != nil, pinned, inserted > chat.replyBarrier,
        let line = chat.lines.last, line.kind == .agent {
        guard !line.text.isEmpty else { return }
        if let entry = mounted["a/\(line.id)/0"] { reveal(entry) }
      }
      shownInsertion = inserted
    #endif
  }
  private static let revealKey = "Tandem.reveal"
  private func reveal(_ entry: Mounted) {
    guard entry.view.frame.intersects(contentView.bounds), let layer = entry.view.layer,
      !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = 0.48
    fade.toValue = 1
    fade.duration = 0.16
    fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
    layer.add(fade, forKey: Self.revealKey)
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
    let trace = FeedTrace.begin("Timeline commit")
    defer { FeedTrace.end("Timeline commit", trace) }
    defer {
      committing = false
      if work.contains(.scroll) { persistReading() }
      startSeek()
      #if !LEGACY_SHARED_ARRIVAL
        checkSharedArrivalAfterLayout()
      #endif
    }
    while !pendingWork.isEmpty {
      let batch = pendingWork
      pendingWork = []
      guard !presentationHidden else { return }
      if batch.contains(.scroll) { applyScroll() }
      // The tail can enter the recovery range before we reach the bottom.
      // Project before mounting stale rows. Recheck after layout below,
      // since measuring estimated heights can also bring the tail closer.
      let returning = batch.contains(.scroll) && deferredThrough != nil && !shouldDeferTail
      if batch.contains(.content) || returning, let state = latestState { project(state) }
      if batch.contains(.measurement) { applyMeasurements() }
      if batch.contains(.viewport) || readingStyle != ReadingPreferences.shared.style {
        invalidate(anchor: reading)
      }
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
    guard !revealingTail, let tail, offsets.indices.contains(tail.index), viewport.height > 0 else { return false }
    return StreamViewport.shouldDefer(
      distanceBelow: offsets[tail.index] - (y + contentView.bounds.height),
      following: pinned, deferred: deferredThrough != nil)
  }

  // A canonical page can match the preview byte for byte. The caller
  // then sets historyReady without publishing another line revision.
  private var settlingPreview: Bool {
    #if LEGACY_CORE
      false
    #else
      (memoryPreview != nil || restorePosition?.indexHint != nil) && chat.historyReady
    #endif
  }

  // The button requests the current cursor from Chat when clicked.
  // An empty page can advance that opaque token without changing a row.
  // Check what is actually displayed, including the retry tooltip.
  private var samePager: Bool {
    #if LEGACY_CORE
      return true
    #else
      guard !rows.isEmpty, rows[0].id == "earlier" else { return chat.earlier.isEmpty }
      guard !chat.earlier.isEmpty, case .earlier(let loading, let error) = rows[0].content else { return false }
      return loading == chat.loadingOlder && SourceText.identical(error, chat.olderError)
    #endif
  }

  private func refreshDisclosure() {
    stamp = -1
    currentPhase = .idle
    submit(.content)
  }

  // Opening a running command is an explicit reading action, even if
  // the user was still following the tail when they clicked.
  private func inspectTool(_ id: String) {
    guard chat.running, !chat.ended, !presentationHidden, pinned || inspectedTool != nil,
      let entry = mounted[id], entry.row.isToolSummary else { return }
    if pinned {
      cancelSeek()
      pinned = false
      notify()
    }
    inspectedTool = (id, entry.view.frame.height)
  }

  func toggleWork(_ id: String) {
    guard !committing, let i = rows.firstIndex(where: { $0.id == id }),
      case .work(_, let expanded) = rows[i].content else { return }
    let memory = Timeline.memory(chat.id)
    inspectedTool = nil
    memory.workDisclosure[id] = !expanded
    // Keep the disclosure under the pointer even for a screenful of tools.
    let wasPinned = pinned
    pinned = false
    saved = readingAnchor(at: i, top: y)
    let answer = rows.dropFirst(i + 1).first?.id
    refreshDisclosure()
    if !expanded, let header = mounted[id] {
      for row in rows.dropFirst(header.index + 1) {
        guard row.id != answer, let entry = mounted[row.id] else { break }
        reveal(entry)
      }
    }
    if abs(maximum - y) < 1 { pinned = true }
    if wasPinned != pinned { notify() }
  }

  private func redirectCollapsedWork(_ hidden: ArraySlice<TimelineRow>, to id: String) {
    guard let mark = layoutAnchor, hidden.contains(where: { $0.id == mark.id }) else { return }
    layoutAnchor = Anchor(id: id, offset: min(mark.offset, 0), indexHint: hidden.startIndex)
  }

  private func finishReply(at index: Int) {
    guard case .reply(let line, _, _, _, _) = rows[index].content else { return }
    let changes = TimelineProjection.review(line, in: chat)
    rows[index].finish(with: changes)
  }

  private func project(_ state: Timeline) {
    let trace = FeedTrace.begin("Project messages")
    defer { FeedTrace.end("Project messages", trace) }
    let resuming = jumping == nil
    let jump = jumping != nil && jumping != state.jump
    jumping = state.jump
    if jump { pinToLatest() }
    if resuming || jump { self.notify() }
    let previousFooter = footer
    let insetChanged = footer != state.footer
    // Capture the old readable area before a simultaneous draft resize
    // and transcript edit. A collapsing composer can expose new rows.
    let beforeInset = insetChanged ? reading : nil
    if insetChanged {
      total += state.footer - footer
      footer = state.footer
    }
    #if LEGACY_CORE
      let version = stamp &+ 1
    #else
      let version = chat.revision
    #endif
    var pagerCurrent = samePager
    #if !LEGACY_CORE
      // A visible pager has the same ID and height in every state. Update
      // it before deciding whether to defer or patch concurrent output.
      // Adding or removing the row still requires structural projection.
      if !pagerCurrent, !chat.earlier.isEmpty, !rows.isEmpty, rows[0].id == "earlier" {
        invalidate(anchor: beforeInset ?? reading)
        rows[0] = .earlier(chat)
        ready = 0..<0
        pagerCurrent = true
      }
    #endif
    guard
      stamp != version || currentPhase != state.phase || preview != state.pending?.row.id
        || arriving != state.arriving || !pagerCurrent
    else {
      if jump || resuming || insetChanged || settlingPreview { invalidate(anchor: beforeInset ?? reading) }
      return
    }
    #if !LEGACY_STREAM && !LEGACY_CORE
      // A server replacement can keep the item ID but shorten the text.
      // Its new suffix must not inherit the previous byte watermark.
      if let buffer = paragraphBuffer, buffer.item != chat.lines.last?.id ||
        !chat.textAppends.accepts(buffer.item, since: stamp) {
        discardParagraph()
      }
      if stamp != version, currentPhase == state.phase, state.pending == nil, preview == nil,
        arriving == state.arriving, pagerCurrent, chat.running, shouldDeferTail,
        let line = chat.lines.last, chat.textAppends.accepts(line.id, since: stamp) {
        // Keep stamp at the last rendered version. A structural mutation
        // invalidates the append range even if several flushes were skipped.
        // Re-presenting an unchanged revision must not postpone the
        // pending suffix. A hidden or resized feed can lose its buffer.
        let needsPreparation = deferredThrough != version || paragraphBuffer == nil
        deferredThrough = version
        if needsPreparation, prepareAfterResize == nil, width > 0, line.text.utf8.count >= ParagraphBuffer.minimum,
          paragraphBuffer != nil || !line.text.utf8.suffix(ParagraphBuffer.minimum).contains(10) {
          if paragraphBuffer == nil { paragraphBuffer = ParagraphBuffer(item: line.id, width: width) }
          #if STREAM_TEST
            preparationRequests += 1
          #endif
          paragraphBuffer?.prepare(line.text)
        }
        if insetChanged { invalidate(anchor: beforeInset) }
        return
      }
    #endif
    deferredThrough = nil
    // Incremental completion can settle via several fast paths. Fold once
    // after the final splice, without scanning or rebuilding older turns.
    let finished = chat.codex && !chat.running && state.phase == .done
    var settleWork = finished && currentPhase == .working
    defer {
      if settleWork, let start = TimelineProjection.foldWork(&rows, memory: Timeline.memory(chat.id),
        onCollapse: redirectCollapsedWork) {
        previewLookup = nil
        ready = 0..<0
        rebuildOffsets(from: start)
      }
    }
    let mark = beforeInset ?? reading
    #if !LEGACY_PROMPT && !LEGACY_CORE
      if (state.pending != nil || preview != nil || arriving != nil || state.arriving != nil
        || currentPhase != .working || chat.lines.last?.kind == .user
        || (stamp < chat.insertedReplyRevision && stamp < chat.replyBarrier)),
        pagerCurrent, mark?.id != "phase", patchPrompt(state, version: version) {
        invalidate(anchor: mark)
        return
      }
    #endif
    invalidate(anchor: mark)
    #if !LEGACY_STREAM && !LEGACY_CORE && !LEGACY_REPLY_BATCH
      #if !LEGACY_TOOL_REPLY
        #if LEGACY_REPLY_REVISIONS
          let tailBarrier = chat.overlapBarrier
        #else
          let tailBarrier = chat.replyTailBarrier
        #endif
      #endif
      if stamp < chat.insertedReplyRevision, chat.codex,
        currentPhase == .working, pagerCurrent,
        state.pending == nil, preview == nil, arriving == state.arriving, knownArrival,
        memoryPreview == nil, restorePosition == nil, saved == nil, mark?.id != "phase",
        let prefix = toolPrefix, let line = chat.lines.last, line.kind == .agent,
        (chat.running && state.phase == .working && prefix.turn == chat.activeTurn)
          || (!chat.running && state.phase == .done && chat.lastStatus == "completed"
            && prefix.turn == chat.lastTurnID) {
        let inserted = chat.insertedReplyRevision
        let replyOnly = version == inserted || chat.textAppends.accepts(line.id, since: inserted)
        #if LEGACY_TOOL_REPLY
          let canInsert = replyOnly
        #else
          // Before this first frame, stdout or a terminal correction can
          // still target the tools directly preceding the new answer.
          let canInsert = replyOnly || tailBarrier == inserted
        #endif
        let needsTools = stamp &+ 1 != inserted || (!replyOnly && prefix.input < chat.lines.count - 1)
        let regular = stamp >= chat.replyBarrier && canInsert
          && insertReply(line, after: prefix, previousFooter: previousFooter,
            changed: needsTools, catchUp: stamp < chat.toolsBeforeReply)
        #if LEGACY_LIVE_INSERT
          let alongside = false
        #else
          let alongside = !regular && prefix.live
            && stamp >= chat.liveInsertion.base
            && insertWhileLive(line, after: prefix, first: chat.liveInsertion.first)
        #endif
        if regular || alongside {
          stamp = version
          currentPhase = state.phase
          lastPrefetch = nil
          ready = 0..<0
          #if STREAM_TEST
            insertedReplies += 1
          #endif
          return
        }
      }
    #endif
    #if !LEGACY_STREAM && !LEGACY_CORE
      // A completed turn removes the working badge and settles the last
      // reply. Only reuse the prefix if no tool, image or pending user row
      // can move, and every unseen edit belongs to this same reply.
      if currentPhase == .working, state.phase == .done, !chat.running,
        state.pending == nil, preview == nil, arriving == state.arriving, knownArrival,
        pagerCurrent, memoryPreview == nil, restorePosition == nil, saved == nil,
        mark?.id != "phase", let tail, let prefix = toolPrefix, !prefix.live,
        prefix.input == chat.lines.count, prefix.output == tail.index + 1,
        rows.count == prefix.output + 1, case .badge(.working) = rows[prefix.output].content,
        let line = chat.lines.last, line.kind == .agent,
        stamp == version || chat.textAppends.accepts(line.id, since: stamp),
        patchReply(line, at: tail.index, part: tail.part, finishing: true) {
        stamp = version
        currentPhase = state.phase
        lastPrefetch = nil
        ready = 0..<0
        #if STREAM_TEST
          settledReplies += 1
        #endif
        return
      }
      if stamp != version, currentPhase == state.phase, state.pending == nil, preview == nil,
        arriving == state.arriving, pagerCurrent, chat.running,
        let tail, let line = chat.lines.last,
        chat.textAppends.accepts(line.id, since: stamp),
        patchReply(line, at: tail.index, part: tail.part) {
        stamp = version
        incrementalUpdates += 1
        ready = 0..<0
        return
      }
    #endif
    #if !LEGACY_STREAM && !LEGACY_CORE && !LEGACY_REPLY_BATCH && !LEGACY_TOOL_REPLY
      if stamp >= tailBarrier, chat.codex, currentPhase == .working, pagerCurrent,
        state.pending == nil, preview == nil, arriving == nil, state.arriving == nil,
        memoryPreview == nil, restorePosition == nil, saved == nil, mark?.id != "phase",
        let prefix = toolPrefix, !prefix.turn.isEmpty, prefix.turn != "generated",
        (chat.running && state.phase == .working && prefix.turn == chat.activeTurn)
          || (!chat.running && state.phase == .done && chat.lastStatus == "completed"
            && prefix.turn == chat.lastTurnID),
        let tail, prefix.input == chat.lines.count, prefix.output == tail.index + 1,
        rows.count == prefix.output + (prefix.live ? 0 : 1), prefix.live || rows.last?.id == "phase",
        let line = chat.lines.last, line.kind == .agent, line.activityTurn == prefix.turn[...],
        line.browserCompletionTitle == nil,
        refreshTail(line, prefix: prefix, previousFooter: previousFooter, revised: stamp < chat.overlapBarrier) {
        #if STREAM_TEST
          if stamp < chat.overlapBarrier { revisedReplies += 1 }
          else { overlappingUpdates += 1 }
        #endif
        stamp = version
        currentPhase = state.phase
        lastPrefetch = nil
        ready = 0..<0
        return
      }
      #if !LEGACY_EARLIER_OUTPUT
        // If the entire change fits the usual suffix and that splice was
        // rejected, respect its validation unless a prior command is live.
        if stamp != version, stamp < chat.toolBarrier, stamp >= chat.earlierOutput.base,
          stamp < tailBarrier || toolsBeforeTail?.live == true,
          chat.earlierOutput.first < chat.lines.count, chat.codex,
          currentPhase == .working, pagerCurrent,
          state.pending == nil, preview == nil, arriving == nil, state.arriving == nil,
          memoryPreview == nil, restorePosition == nil, saved == nil, mark?.id != "phase",
          let prefix = toolPrefix, !prefix.turn.isEmpty, prefix.turn != "generated",
          (chat.running && state.phase == .working && prefix.turn == chat.activeTurn)
            || (!chat.running && state.phase == .done && chat.lastStatus == "completed"
              && prefix.turn == chat.lastTurnID),
          patchEarlierOutput(from: chat.earlierOutput.first, previousFooter: previousFooter) {
          stamp = version
          currentPhase = state.phase
          if !chat.running { lastPrefetch = nil }
          ready = 0..<0
          #if STREAM_TEST
            earlierOutputUpdates += 1
          #endif
          return
        }
      #endif
    #endif
    #if !LEGACY_TOOLS && !LEGACY_CORE
      if stamp != version, stamp >= chat.toolBarrier, currentPhase == .working,
        state.phase == .working, state.pending == nil, preview == nil,
        arriving == state.arriving, pagerCurrent, chat.running,
        let toolPrefix, patchTools(after: toolPrefix, previousFooter: previousFooter) {
        stamp = version
        toolUpdates += 1
        ready = 0..<0
        return
      }
    #endif
    var prepend = 0
    var tailRevision: Bool?
    #if !LEGACY_CORE && !LEGACY_PREPEND
      // Chat checked the inserted turns against the old head. A working
      // reply must also prove every intervening edit on both sides.
      let completing = !chat.running && currentPhase == .working && state.phase == .done
      if chat.codex, currentPhase == state.phase || completing, preview == nil, state.pending == nil,
        arriving == nil, state.arriving == nil, rows.first?.id == "earlier" {
        if !chat.running, !completing, state.phase == .idle || state.phase == .done,
          tail == nil, stamp &+ 1 == version {
          prepend = chat.prependedCount
        }
        #if !LEGACY_ACTIVE_PAGE
          if chat.running && state.phase == .working || completing {
            if tail != nil {
              prepend = chat.prependedForReply(since: stamp)
              #if !LEGACY_TAIL_PAGE
                if prepend == 0, let page = chat.prependedForTail(since: stamp) {
                  prepend = page.count
                  tailRevision = page.revised
                }
              #endif
            } else {
              #if !LEGACY_TOOL_PAGE
                prepend = chat.prependedForTools(since: stamp)
              #endif
            }
          }
        #endif
        if prepend > 0 {
          if chat.lines.indices.contains(prepend), let head = rows.dropFirst().first {
            let retained = chat.lines[prepend]
            let expected = retained.kind == .agent ? "a/" + retained.id + "/0" : "m/" + retained.id
            if !SourceText.identical(head.id, expected)
              || ((chat.running || completing) && !prepareLivePrepend(prepend, version: version,
                previousFooter: previousFooter, tailRevision: tailRevision)) {
              prepend = 0
            }
          } else { prepend = 0 }
        }
      }
    #endif
    lastPrefetch = nil
    stamp = version
    currentPhase = state.phase
    preview = state.pending?.row.id
    arriving = state.arriving
    var projection = TimelineProjection(state, prepending: prepend, finished: finished,
      retaining: tail, prefix: toolPrefix, beforeTail: toolsBeforeTail,
      slices: &slices, onCollapse: redirectCollapsedWork)
    if prepend == 0 { settleWork = false }
    tail = projection.tail
    toolPrefix = projection.toolPrefix
    toolsBeforeTail = projection.toolsBeforeTail
    projectedUsers = projection.projectedUsers
    landingIndex = projection.landingIndex
    previewLookup = nil
    ready = 0..<0
    if prepend > 0 {
      // Shifting both ends can invalidate the distance from the end as
      // well as the old index. Translate only a confirmed retained row.
      let shift = projection.rows.count - 1
      if let mark = layoutAnchor, mark.owner == chat.id, let i = mark.indexHint,
        i > 0, rows.indices.contains(i), SourceText.identical(rows[i].id, mark.id) {
        layoutAnchor?.indexHint = i + shift
      }
      if projection.rows.last?.isUserMessage == true, rows.count > 1, rows[1].isUserMessage {
        projection.rows[projection.rows.count - 1].joinedToNext = true
      }
      rows.replaceSubrange(0..<1, with: projection.rows)
      if chat.running {
        // Input counts raw messages. Output counts rendered rows including
        // Markdown pieces and the optional replacement for the old pager.
        tail?.index += shift
        // appendReply creates current input boundaries. A retained tail
        // or tool group still points into the input before the prepend.
        if toolPrefix?.input != chat.lines.count {
          toolPrefix?.input += prepend
          toolsBeforeTail?.input += prepend
        }
        toolPrefix?.output += shift
        toolsBeforeTail?.output += shift
      }
      #if STREAM_TEST
        prependUpdates += 1
      #endif
    } else {
      preserveReading(replacingFrom: 0, with: projection.rows, footer: previousFooter, seen: projection.seen)
      rows = projection.rows
    }
    #if !LEGACY_CORE && !LEGACY_HISTORY_WINDOW
      if prepend == 0 {
        historyGapIndex = chat.historyWindow.gap == nil ? nil : rows.firstIndex { $0.id == "history-gap" }
      } else {
        historyGapIndex? += projection.rows.count - 1
      }
    #endif
    if prepend == 0 || !prependOffsets(projection.rows.count) { rebuildOffsets(pruning: prepend == 0) }
    if prepend == 0 { resolvePreview(using: projection.seen) }
  }
  #if !LEGACY_CORE && !LEGACY_PREPEND
    private func prepareLivePrepend(_ count: Int, version: Int, previousFooter: CGFloat,
      tailRevision: Bool?) -> Bool {
      let turn = chat.running ? chat.activeTurn : chat.lastTurnID
      guard restorePosition == nil, memoryPreview == nil, landingIndex == nil,
        var boundary = toolPrefix, !turn.isEmpty, boundary.turn == turn,
        let line = chat.lines.last, line.activityTurn == turn[...]
      else { return false }
      // A tail rebuild resets the dirty height range. Commit any earlier
      // measurements against the still unshifted rows before touching it.
      updateOffsets()
      if tail == nil {
        guard toolsBeforeTail == nil, boundary.turn != "generated",
          boundary.input <= chat.lines.count - count, boundary.output <= rows.count
        else { return false }
        if line.kind == .user {
          return stamp &+ 1 == version && boundary.input == chat.lines.count - count
            && boundary.output + 1 == rows.count && rows.last?.id == "phase"
            && boundary.output > 0 && SourceText.identical(rows[boundary.output - 1].id, "m/" + line.id)
        }
        // The raw input has already moved. Output offsets still refer to the
        // old view until the pager is replaced. Validate and regroup only the
        // same-turn suffix, including any change to the working badge.
        boundary.input += count
        if line.kind == .agent {
          let end = chat.lines.count - 1
          guard boundary.input <= end, saved == nil, layoutAnchor?.id != "phase" else { return false }
          return insertReply(line, after: boundary, previousFooter: previousFooter,
            changed: boundary.input < end, catchUp: false)
        }
        return patchTools(after: boundary, previousFooter: previousFooter)
      }
      guard line.kind == .agent, let tail, rows.indices.contains(tail.index),
        boundary.input == chat.lines.count - count,
        boundary.output == tail.index + 1, rows.count == boundary.output + (boundary.live ? 0 : 1),
        boundary.live || rows.last?.id == "phase",
        case .reply(let old, _, _, true, true) = rows[tail.index].content, SourceText.identical(old.id, line.id)
      else { return false }
      if let revised = tailRevision {
        guard boundary.turn != "generated", saved == nil, layoutAnchor?.id != "phase",
          line.browserCompletionTitle == nil else { return false }
        // The old row offsets still apply until the head is spliced. Only
        // raw input indices have moved. Rebuild the tools too, even when
        // the answer is unchanged, to settle their live flags and badge.
        boundary.input += count
        return refreshTail(line, prefix: boundary, previousFooter: previousFooter,
          revised: revised, prepended: count)
      }
      if stamp &+ 1 == version { return true }
      // The verified appends may have been deferred while reading. Apply
      // them to the existing tail before shifting its row and input indices.
      return patchReply(line, at: tail.index, part: tail.part)
    }
  #endif

  // A settled plain reply may not own a scanner. Its first piece still exists.
  private func removedPiece(_ id: String, of source: String) -> (part: Int, last: Int)? {
    guard id.hasPrefix("a/"), !id.hasSuffix("/0"), let slash = id.lastIndex(of: "/"),
      let part = Int(id[id.index(after: slash)...]) else { return nil }
    let last = max(1, slices[source]?.pieces.count ?? 1) - 1
    return part > last ? (part, last) : nil
  }
  private func resolvePreview(using seen: Set<String>?, tailGrowth: Int = 0) {
    let pending = memoryPreview ?? saved ?? restorePosition
    guard var mark = pending ?? layoutAnchor, mark.owner == chat.id,
      mark.sourceID != nil || !mark.neighbors.isEmpty,
      hintedIndex(mark.id, offset: mark.offset, index: mark.indexHint, distance: mark.distanceFromEnd) == nil
    else { return }
    // If both ends of the suffix changed, the old distance misses by
    // exactly the number of new trailing pieces. Still verify the ID.
    if tailGrowth > 0, mark.distanceFromEnd > 0, mark.distanceFromEnd <= rows.count,
      let i = hintedIndex(mark.id, offset: mark.offset, index: mark.indexHint,
        distance: mark.distanceFromEnd + tailGrowth) {
      previewLookup = (mark.id, mark.owner, i, [])
      return
    }
    // Only a complete projection proves a message disappeared. A local
    // correction can remove its trailing pieces without removing the ID.
    // Plain replies can bypass the slice cache, so always allow piece zero.
    func absent(_ id: String, source: String?) -> Bool {
      guard let source else { return false }
      return seen?.contains(source) == false || removedPiece(id, of: source) != nil
    }
    let missing = absent(mark.id, source: mark.sourceID)
    guard missing || pending != nil else { return }
    // Filter a copy for this projection, retaining the snapshot for later pages.
    mark.neighbors.removeAll { absent($0.id, source: $0.sourceID) }
    if missing {
      previewLookup = (mark.id, mark.owner, nil, matchedNeighbors(mark, tailGrowth: tailGrowth))
    } else {
      _ = locateAnchor(mark, preview: true)
    }
  }
  private func preserveReading(replacingFrom start: Int, with next: [TimelineRow], footer: CGFloat,
    seen: Set<String>? = nil) {
    // Use the first invalidation's mark if scrolling and content coalesced.
    guard let mark = layoutAnchor, let i = mark.indexHint, i >= start else { return }
    if next.indices.contains(i - start), next[i - start].id == mark.id,
      mark.promptID == nil || next[i - start].sourceID == mark.promptID { return }
    layoutAnchor = preservingVisibleRows(mark, footer: footer, seen: seen)
  }

  private var knownArrival: Bool {
    guard arriving != nil else { return true }
    #if !LEGACY_PROMPT && !LEGACY_CORE
      guard let receipt = chat.promptReceipt, let i = landingIndex, rows.indices.contains(i),
        case .group(let group, nil, true) = rows[i].content, group.userIndex != nil,
        group.rows.count == 1, group.rows[0].kind == .user else { return false }
      return SourceText.identical(group.id, receipt.echo?.id ?? receipt.local)
    #else
      return false
    #endif
  }

  #if !LEGACY_PROMPT && !LEGACY_CORE
    // A pending user row, its local append and the echo may each arrive
    // on a separate frame. Only the exact append and echo revisions prove
    // the rest of the conversation has not changed.
    private func patchPrompt(_ state: Timeline, version: Int) -> Bool {
      let finished = !chat.running && state.phase == .done && chat.lastStatus == "completed"
      guard chat.codex, (chat.running && state.phase == .working) || finished, chat.historyReady,
        let users = projectedUsers, stamp >= 0, restorePosition == nil,
        saved == nil, memoryPreview == nil else { return false }
      // Retire an existing animation host independently of this frame's
      // suffix edit. Keep the old stamp until the edit is verified below
      // or handled by the ordinary insertion, append or full projection.
      if arriving != nil, state.arriving == nil, preview == state.pending?.row.id,
        (stamp == version && currentPhase == state.phase) || (preview == nil && knownArrival),
        let i = landingIndex, rows.indices.contains(i), rows.count - i <= 64,
        case .group(let group, nil, true) = rows[i].content,
        group.userIndex != nil, group.rows.count == 1, group.rows[0].kind == .user {
        rows[i] = TimelineRow(id: "m/" + group.id, content: .group(group, nil, false), estimate: 60)
        self.arriving = nil
        landingIndex = nil
        previewLookup = nil
        ready = 0..<0
        rebuildOffsets(from: i)
        if stamp == version && currentPhase == state.phase { return true }
      }
      guard tail == nil else { return false }
      let replace = currentPhase == .working
      let turn = finished ? chat.lastTurnID : chat.activeTurn
      let question: Line
      let rawCount: Int
      var answer: Line?
      if let pending = state.pending {
        guard !finished, !replace, turn.isEmpty, pending.index == users, stamp == version,
          pending.row.kind == .user, !pending.row.id.isEmpty,
          !pending.row.id.contains("/"), chat.pendingUser == nil || chat.pendingUser?.id == pending.row.id
        else { return false }
        question = pending.row
        rawCount = chat.lines.count
      } else {
        guard let receipt = chat.promptReceipt, !receipt.local.isEmpty,
          chat.lines.indices.contains(receipt.index) else { return false }
        question = chat.lines[receipt.index]
        guard question.kind == .user else { return false }
        let local = receipt.base &+ 1
        let posted = receipt.echo?.revision ?? local
        if let echo = receipt.echo {
          guard posted == local &+ 1, SourceText.identical(question.id, echo.id),
            !turn.isEmpty, question.activityTurn == turn[...] else { return false }
        } else if !SourceText.identical(question.id, receipt.local) { return false }
        if chat.lines.count == receipt.index + 2 {
          // Exactly one new reply, followed only by its verified appends.
          // The upsert miss proves this reply ID did not exist in history.
          let inserted = chat.insertedReplyRevision
          guard inserted == posted &+ 1, let last = chat.lines.last, last.kind == .agent,
            !turn.isEmpty, last.activityTurn == turn[...], last.browserCompletionTitle == nil,
            slices[last.id] == nil, version == inserted || chat.textAppends.accepts(last.id, since: inserted)
          else { return false }
          answer = last
        } else if chat.lines.count != receipt.index + 1 || version != posted { return false }
        if replace {
          guard stamp == (preview == nil ? local : receipt.base), stamp != version,
            rows.count >= 2, case .badge(.working) = rows.last?.content,
            case .group(let old, nil, _) = rows[rows.count - 2].content,
            old.userIndex == users - 1, old.rows.count == 1, old.rows[0].kind == .user,
            SourceText.identical(old.id, receipt.local),
            preview == nil || preview == receipt.local else { return false }
        } else if stamp != receipt.base { return false }
        rawCount = receipt.index
      }
      let user = replace ? users - 1 : users
      guard turn != "generated", (replace || ((currentPhase == .idle || currentPhase == .done)
        && preview == nil && arriving == nil)), user >= 0,
        state.arriving == nil || state.arriving == user,
        // A prior tool for the same turn owns its clock. Match the
        // byte-fast, Character-aware turn key once per historical tool.
        !chat.lines.prefix(rawCount).contains(where: {
          $0.id == question.id || ($0.kind == .tool && !turn.isEmpty && $0.turnKey == turn[...])
        }) else { return false }
      let start = rows.count - (replace ? 2 : 0)
      let landing = state.arriving != nil
      let group = RunGroup(rows: [question], userIndex: user, questionID: state.pending == nil ? question.id : nil)
      if replace { rows.removeLast(2) }
      if !replace, rows.last?.isUserMessage == true { rows[rows.count - 1].joinedToNext = true }
      rows.append(TimelineRow(id: landing ? "landing" : "m/" + question.id,
        content: .group(group, nil, landing), estimate: 60))
      landingIndex = landing ? start : nil
      toolsBeforeTail = nil
      let prefix = ToolPrefix(input: rawCount + (state.pending == nil ? 1 : 0), output: rows.count,
        live: false, timed: false, turn: turn, questionID: group.questionID)
      if let answer {
        appendReply(answer, after: prefix, timed: false)
        #if STREAM_TEST
          batchedPrompts += 1
        #endif
      } else {
        toolPrefix = prefix
        if !finished { rows.append(TimelineRow(id: "phase", content: .badge(.working), estimate: 20)) }
      }
      stamp = version
      projectedUsers = user + 1
      currentPhase = state.phase
      preview = state.pending?.row.id
      arriving = state.arriving
      previewLookup = nil
      lastPrefetch = nil
      ready = 0..<0
      // An append begins just beyond the old offsets array.
      rebuildOffsets(from: replace ? start : max(0, start - 1))
      return true
    }
  #endif

  // With no unseen tool updates the working badge proves no active tool
  // is hidden. Otherwise verify and reproject the complete tool suffix.
  private func insertReply(_ line: Line, after prefix: ToolPrefix, previousFooter: CGFloat,
    changed: Bool, catchUp: Bool) -> Bool {
    let end = chat.lines.count - 1, badge = rows.count - 1
    guard end > 0, !prefix.live,
      !prefix.turn.isEmpty, prefix.turn != "generated", line.activityTurn == prefix.turn[...],
      line.browserCompletionTitle == nil, slices[line.id] == nil else { return false }
    if changed || (prefix.input < end && rows.last?.id != "phase") {
      return patchTools(after: prefix, previousFooter: previousFooter, then: line,
        mode: catchUp ? .catchUp : .insert)
    }
    guard badge > 0, case .badge(.working) = rows[badge].content else { return false }
    let previous = chat.lines[end - 1]
    var timed = prefix.timed
    switch rows[badge - 1].content {
    case .group(let group, _, let landing):
      guard !landing || (group.userIndex != nil && badge - 1 == landingIndex),
        tail == nil, let last = group.rows.last, last.id == previous.id,
        last.kind == previous.kind else { return false }
      if last.kind == .tool {
        guard prefix.input < end, prefix.output < badge,
          last.activityTurn == prefix.turn[...], !group.live else { return false }
        timed = true
      } else {
        guard last.kind == .user, prefix.input == end, prefix.output == badge else { return false }
      }
    case .reply(let old, _, _, true, true):
      guard tail?.index == badge - 1, old.id == previous.id,
        prefix.input == end, prefix.output == badge else { return false }
    default: return false
    }
    let first = tail?.index ?? badge
    settlePreviousReply()
    rows.removeLast()
    appendReply(line, after: prefix, timed: timed)
    previewLookup = nil
    rebuildOffsets(from: first)
    return true
  }

  private func appendReply(_ line: Line, after prefix: ToolPrefix, timed: Bool, live: Bool = false) {
    // A whole reply can arrive between frames or while this tab is hidden.
    // Match the full projection's scanner ownership even on its first frame.
    if !chat.running && StreamViewport.isSinglePlainPiece(line.text) {
      if !slices.isEmpty { slices[line.id] = nil }
      rows.append(TimelineRow.reply(line, prefix.questionID, line.text, 0, true, false))
    } else {
      let pieces = slices[line.id, default: ReplySlices()].render(line.text)
      for (i, piece) in pieces.enumerated() {
        let last = i == pieces.count - 1
        let streaming = last && chat.running
        if streaming { tail = (rows.count, i) }
        rows.append(TimelineRow.reply(line, prefix.questionID, piece, i, last, streaming))
      }
    }
    guard chat.running else {
      if !line.text.isEmpty { finishReply(at: rows.count - 1) }
      toolPrefix = nil
      toolsBeforeTail = nil
      return
    }
    toolsBeforeTail = prefix.input < chat.lines.count - 1 ? prefix : nil
    toolPrefix = ToolPrefix(input: chat.lines.count, output: rows.count, live: live,
      timed: timed, turn: prefix.turn, questionID: prefix.questionID)
    if !live { rows.append(TimelineRow(id: "phase", content: .badge(.working), estimate: 20)) }
  }

  private func settlePreviousReply() {
    toolsBeforeTail = nil
    if let tail, case .reply(let line, let question, let piece, _, _) = rows[tail.index].content {
      rows[tail.index] = TimelineRow.reply(line, question, piece, tail.part, true, false)
      if StreamViewport.isSinglePlainPiece(line.text) { slices[line.id] = nil }
      self.tail = nil
    }
  }

  // A previous command, before the final tool run, already hides the
  // working badge. Verify the displayed suffix and catch up the old
  // answer before settling it.
  private func insertWhileLive(_ line: Line, after prefix: ToolPrefix, first: Int) -> Bool {
    let end = chat.lines.count - 1
    guard end > 0, !rows.isEmpty, rows.last?.id != "phase", prefix.timed,
      !prefix.turn.isEmpty, prefix.turn != "generated", line.activityTurn == prefix.turn[...],
      line.photos.isEmpty, line.label.isEmpty, line.activity == nil,
      line.browserCompletionTitle == nil, slices[line.id] == nil else { return false }
    let previousAnswer = chat.lines[end - 1].kind == .agent
    if previousAnswer {
      guard prefix.input == end, prefix.output == rows.count,
        tail?.index == rows.count - 1 else { return false }
    } else {
      guard prefix.input < end, prefix.output < rows.count, tail == nil else { return false }
    }
    let start = min(first, previousAnswer ? end - 1 : prefix.input)
    return patchEarlierOutput(from: start, inserting: line)
  }

  // A finished command can expose the working badge or leave an earlier
  // group live. Recompute both answers only if we can see the whole active
  // turn within the same bound. A prior user row excludes older tools.
  private func remainingTools(end: Int, first: Int, boundary: Int, turn: String,
    limit: Int) -> (live: Bool, earlier: Bool)? {
    var live = false, earlier = false
    for i in chat.lines[..<end].indices.reversed() {
      let line = chat.lines[i]
      if line.kind == .user { return i < first ? (live, earlier) : nil }
      guard end - i <= limit, line.activityTurn == turn[...], line.label != "imageGeneration"
      else { return nil }
      if line.kind == .tool && line.activity?.state == .active {
        live = true
        if i < boundary { earlier = true }
      }
    }
    return (live, earlier)
  }

  // Stage changes until every ID and group in the suffix has matched.
  private struct OutputPatch {
    var rows = [(Int, TimelineRow)]()
    var splice: (range: Range<Int>, rows: [TimelineRow])?
    var scanners = [(String, ReplySlices?)]()
    var resize = Int.max
    var pieces = 0
    var bytes = 0
  }

  private func prepareCorrection(_ line: Line, question: String?, end: Int, parts: Int,
    limit: Int, patch: inout OutputPatch) -> Bool {
    // Bound both the changed text and the affected display rows, even
    // for a batch of corrections or a single deeply split response.
    let length = line.text.utf8.count
    guard patch.splice == nil, length <= 16_384 - patch.bytes, parts <= limit - patch.pieces,
      line.photos.isEmpty, line.label.isEmpty, line.activity == nil,
      line.browserCompletionTitle == nil else { return false }
    let pieces: [String]
    if StreamViewport.isSinglePlainPiece(line.text) {
      pieces = [line.text]
      if slices[line.id] != nil { patch.scanners.append((line.id, nil)) }
    } else {
      var scanner = slices[line.id] ?? ReplySlices()
      pieces = scanner.render(line.text)
      patch.scanners.append((line.id, scanner))
    }
    if pieces.count != parts {
      // Changing the piece count moves every later row. Admit just one
      // settled replacement and bound both the original and new suffix.
      let start = end - parts
      guard patch.rows.isEmpty, !pieces.isEmpty, rows.count - start <= limit,
        pieces.count <= limit - (rows.count - end),
        case .reply(let old, _, _, true, false) = rows[end - 1].content,
        old.text.utf8.count <= 16_384 else { return false }
      for i in 0..<parts {
        let row = rows[start + i]
        guard SourceText.identical(row.id, "a/\(line.id)/\(i)"),
          case .reply(let source, let q, _, let final, false) = row.content,
          SourceText.identical(source.id, line.id), q == question, final == (i == parts - 1)
        else { return false }
      }
      patch.splice = (start..<end, pieces.indices.map {
        TimelineRow.reply(line, question, pieces[$0], $0, $0 == pieces.count - 1, false)
      })
      patch.resize = start
      patch.pieces = pieces.count
      patch.bytes = max(length, old.text.utf8.count)
      return true
    }
    for i in pieces.indices {
      let index = end - parts + i
      let row = TimelineRow.reply(line, question, pieces[i], i, i == parts - 1, false)
      guard SourceText.identical(rows[index].id, row.id) else { return false }
      if rows[index].estimate != row.estimate && heights[row.id] == nil {
        guard rows.count - index <= limit else { return false }
        patch.resize = min(patch.resize, index)
      }
      patch.rows.append((index, row))
    }
    patch.pieces += parts
    patch.bytes += length
    return true
  }

  // Shell output doesn't change grouping, estimates or duration.
  // Match a bounded suffix backwards, skipping even long Markdown replies
  // by piece count. Don't mutate anything until all identities are proven.
  private func patchEarlierOutput(from first: Int, inserting reply: Line? = nil,
    previousFooter: CGFloat? = nil) -> Bool {
    let count = chat.lines.count - (reply == nil ? 0 : 1), limit = 64
    guard count - first <= limit, let prefix = toolPrefix else { return false }
    var input = count, output = rows.count
    if rows.last?.id == "phase" { output -= 1 }
    var patch = OutputPatch()
    var appended: Line?
    var finished = false
    while input > first {
      guard output > 0 else { return false }
      let row = rows[output - 1]
      switch row.content {
      case .reply(let old, let question, _, true, let streaming):
        let line = chat.lines[input - 1]
        let parts = slices[old.id]?.pieces.count ?? 1
        guard line.kind == .agent, line.activityTurn == prefix.turn[...],
          SourceText.identical(old.id, line.id), parts > 0, parts <= output,
          rows[output - parts].id == "a/" + line.id + "/0",
          streaming == (input == count) else { return false }
        if streaming {
          // With an unseen insertion the previously streaming reply may
          // have been corrected afterwards. Prove append-only reuse.
          if reply != nil && !SourceText.starts(line.text, with: old.text) { return false }
          if old.text.utf8.count != line.text.utf8.count {
            guard tail?.index == output - 1, tail?.part == parts - 1 else { return false }
            appended = line
          }
        } else if !SourceText.identical(old.text, line.text) {
          guard prepareCorrection(line, question: question, end: output, parts: parts,
            limit: limit, patch: &patch) else { return false }
        }
        output -= parts
        input -= 1
      case .group(var group, let timed, false):
        let start = input - group.rows.count
        guard start >= 0, count - start <= limit, !group.rows.isEmpty else { return false }
        var changed = false
        for (i, old) in group.rows.enumerated() {
          let line = chat.lines[start + i]
          guard line.kind == .tool, line.activityTurn == prefix.turn[...],
            line.label != "imageGeneration", SourceText.identical(old.id, line.id)
          else { return false }
          if old.activity?.state != line.activity?.state {
            guard group.live, old.activity?.state == .active, line.activityKind == .shell,
              let state = line.activity?.state, state == .done || state == .failed || state == .declined
            else { return false }
            finished = true
            changed = true
          } else if old.text.utf8.count != line.text.utf8.count { changed = true }
        }
        if changed {
          group.rows = Array(chat.lines[start..<input])
          if group.live { group.live = group.rows.contains { $0.activity?.state == .active } }
          patch.rows.append((output - 1, TimelineRow(id: row.id,
            content: .group(group, timed, false), estimate: row.estimate)))
        }
        output -= 1
        input = start
      default: return false
      }
    }
    guard reply != nil || !patch.rows.isEmpty || patch.splice != nil else { return false }
    var visibility: (live: Bool, earlier: Bool)?
    if finished {
      guard rows.last?.id != "phase", let current = remainingTools(end: count, first: first,
        boundary: toolsBeforeTail?.input ?? prefix.input, turn: prefix.turn, limit: limit),
        chat.running || !current.live else { return false }
      visibility = current
    } else if !chat.running && (patch.pieces == 0 || rows.last?.id != "phase") { return false }
    var tailGrowth = 0
    if var splice = patch.splice {
      let end = splice.range.upperBound
      guard reply == nil, patch.rows.isEmpty, !finished,
        prefix.output >= end, (tail?.index ?? end) >= end,
        (toolsBeforeTail?.output ?? end) >= end else { return false }
      let shift = splice.rows.count - splice.range.count
      if let line = appended {
        // A flush can also extend the streaming answer. Prove the prefix
        // and stage its mutable end before writing either changed reply.
        guard let tail, prefix.output == tail.index + 1,
          case .reply(let old, let q, _, true, true) = rows[tail.index].content,
          SourceText.identical(rows[tail.index].id, "a/\(line.id)/\(tail.part)"),
          line.photos.isEmpty, line.label.isEmpty, line.activity == nil,
          line.text.utf8.count <= 16_384 - patch.bytes, line.browserCompletionTitle == nil,
          SourceText.starts(line.text, with: old.text),
          var scanner = slices[line.id], scanner.pieces.count == tail.part + 1
        else { return false }
        scanner.appendVerified(line.text)
        tailGrowth = scanner.pieces.count - tail.part - 1
        guard tailGrowth >= 0, rows.count - splice.range.lowerBound + shift + tailGrowth <= limit
        else { return false }
        patch.scanners.append((line.id, scanner))
        splice.rows.append(contentsOf: rows[end..<tail.index])
        for i in tail.part..<scanner.pieces.count {
          let last = i == scanner.pieces.count - 1
          splice.rows.append(TimelineRow.reply(line, q, scanner.pieces[i], i, last, last))
        }
        splice.range = splice.range.lowerBound..<(tail.index + 1)
      }
      preserveReading(replacingFrom: splice.range.lowerBound, with: splice.rows,
        footer: previousFooter ?? footer)
      rows.replaceSubrange(splice.range, with: splice.rows)
      tail?.index += shift + tailGrowth
      tail?.part += tailGrowth
      toolPrefix?.output += shift + tailGrowth
      toolsBeforeTail?.output += shift
      lastPrefetch = nil
    } else if let appended {
      guard let tail, patchReply(appended, at: tail.index, part: tail.part) else { return false }
    }
    for (id, scanner) in patch.scanners { slices[id] = scanner }
    for (i, row) in patch.rows { rows[i] = row }
    if let visibility {
      toolPrefix?.live = tail == nil ? visibility.earlier : visibility.live
      toolsBeforeTail?.live = visibility.earlier
    }
    let last = min(patch.resize, rows.count - 1)
    if let reply, let boundary = toolPrefix {
      settlePreviousReply()
      appendReply(reply, after: boundary, timed: true, live: visibility?.live ?? true)
    } else if !chat.running {
      settlePreviousReply()
      toolPrefix = nil
      if rows.last?.id == "phase" { rows.removeLast() }
      if case .reply(let answer, _, _, true, _)? = rows.last?.content, !answer.text.isEmpty {
        finishReply(at: rows.count - 1)
      }
    } else if visibility?.live == false {
      rows.append(TimelineRow(id: "phase", content: .badge(.working), estimate: 20))
    } else if patch.resize == .max { return true }
    previewLookup = nil
    rebuildOffsets(from: last)
    if patch.splice != nil { resolvePreview(using: nil, tailGrowth: tailGrowth) }
    return true
  }

  private func refreshTail(_ line: Line, prefix: ToolPrefix, previousFooter: CGFloat,
    revised: Bool, prepended: Int = 0) -> Bool {
    guard let tail, case .reply(let old, _, _, true, true) = rows[tail.index].content,
      SourceText.identical(old.id, line.id) else { return false }
    let start = tail.index - tail.part
    if var before = toolsBeforeTail {
      guard !before.live, before.turn == prefix.turn, start > before.output,
        rows[before.output].isToolSummary else { return false }
      before.input += prepended
      return patchTools(after: before, previousFooter: previousFooter, then: line,
        mode: revised ? .replace : .append)
    }
    // A missing boundary before actual tools can indicate a generated
    // image or ambiguous IDs. Never discard those rows to patch the answer.
    guard !prefix.live, chat.lines.dropLast().last?.kind != .tool else { return false }
    if !revised {
      guard prepended > 0, !chat.running else { return false }
      return patchReply(line, at: tail.index, part: tail.part, finishing: true)
    }
    preserveReading(replacingFrom: start, with: [], footer: previousFooter)
    previewLookup = nil
    self.tail = nil
    rows.removeSubrange(start...)
    appendReply(line, after: prefix, timed: prefix.timed)
    rebuildOffsets(from: start)
    return true
  }

  private enum ToolProjection { case insert, catchUp, append, replace }

  private func patchTools(after prefix: ToolPrefix, previousFooter: CGFloat,
    then reply: Line? = nil, mode: ToolProjection = .insert) -> Bool {
    let end = chat.lines.count - (reply == nil ? 0 : 1)
    guard reply != nil || prefix.turn == chat.activeTurn, prefix.input < end,
      prefix.output <= rows.count else { return false }
    let suffix = chat.lines[prefix.input..<end]
    // Generated images float past the answer and may cross this boundary.
    // Cross-turn updates and malformed/replayed IDs use the full reconciler.
    var ids = Set<String>()
    for line in suffix {
      guard line.kind == .tool, line.label != "imageGeneration",
        chat.codex ? line.activityTurn == prefix.turn[...] : line.activityTurn == nil,
        ids.insert(line.id).inserted else { return false }
    }
    // A newly exposed tool group leader can shadow the following reply
    // in the full projection, even if it was previously hidden in a group.
    if let reply, ids.contains(reply.id) { return false }
    var replacement = [TimelineRow]()
    var live = prefix.live
    var timed = prefix.timed
    for var group in RunGroup.group(suffix) {
      group.questionID = prefix.questionID
      group.live = chat.running && group.rows.contains { $0.activity?.state == .active }
      live = live || group.live
      var durationTurn: String?
      #if !LEGACY_CORE
        if !timed && chat.codex { durationTurn = prefix.turn }
      #endif
      timed = true
      replacement.append(TimelineRow(id: "m/" + group.id,
        content: .group(group, durationTurn, false), estimate: 20))
    }
    if reply == nil && !live {
      replacement.append(TimelineRow(id: "phase", content: .badge(.working), estimate: 20))
    }
    var start = prefix.output
    switch mode {
    case .append, .replace:
      guard let reply, let tail, let prior = toolPrefix,
        case .reply(let old, _, _, true, true) = rows[tail.index].content else { return false }
      let end = tail.index - tail.part
      // Stable tool identities keep their estimates and measured heights.
      // Refresh their snapshots without recreating the frozen Markdown rows.
      if mode == .append, start + replacement.count == end,
        zip(rows[start..<end], replacement).allSatisfy({ $0.isToolSummary && $0.id == $1.id }) {
        if !chat.running || old.text.utf8.count != reply.text.utf8.count {
          guard patchReply(reply, at: tail.index, part: tail.part, finishing: !chat.running)
          else { return false }
        }
        rows.replaceSubrange(start..<end, with: replacement)
        if chat.running && live != prior.live {
          if live { rows.removeLast() }
          else { rows.append(TimelineRow(id: "phase", content: .badge(.working), estimate: 20)) }
          toolPrefix?.live = live
          rebuildOffsets(from: tail.index)
        }
        return true
      }
      self.tail = nil
    case .catchUp:
      // Only an append to the last agent row can precede these tools.
      // Validate everything before settling it, as it may grow new slices.
      guard let tail, prefix.input > 0, prefix.output == tail.index + 1,
        rows.count == prefix.output + 1, case .badge(.working) = rows[prefix.output].content,
        chat.lines[prefix.input - 1].kind == .agent,
        patchReply(chat.lines[prefix.input - 1], at: tail.index, part: tail.part, finishing: true)
      else { return false }
      start = rows.count
    case .insert:
      settlePreviousReply()
    }
    preserveReading(replacingFrom: start, with: replacement, footer: previousFooter)
    previewLookup = nil
    rows.replaceSubrange(start..., with: replacement)
    if let reply {
      // Settling the preceding answer can have added slices before these tools.
      var boundary = prefix
      boundary.output = start
      appendReply(reply, after: boundary, timed: timed, live: live)
    }
    // The preceding reply may have lost its streaming style. Also cover
    // an append past the previous end when another tool already hid the badge.
    rebuildOffsets(from: max(0, start - 1))
    return true
  }

  private func patchReply(_ line: Line, at index: Int, part: Int, finishing: Bool = false) -> Bool {
    guard case .reply(let old, let question, _, true, true) = rows[index].content,
      old.id == line.id, !chat.codex || line.browserCompletionTitle == nil,
      slices[line.id]?.pieces.count == part + 1 else { return false }
    if !finishing || stamp != chat.revision { slices[line.id]?.appendVerified(line.text) }
    guard let pieces = slices[line.id]?.pieces else { return false }
    if pieces.count > part + 1 { previewLookup = nil }
    for i in part..<pieces.count {
      let last = i == pieces.count - 1
      let row = TimelineRow.reply(line, question, pieces[i], i, last, last && !finishing)
      if i == part { rows[index] = row }
      else { rows.insert(row, at: index + i - part) }
    }
    if finishing {
      if toolPrefix?.live != true { rows.removeLast() } // active tools already hid the badge
      if !chat.running, line.id == chat.lines.last?.id, !line.text.isEmpty {
        finishReply(at: index + pieces.count - 1 - part)
      }
      tail = nil
      toolPrefix = nil
      toolsBeforeTail = nil
      previewLookup = nil
      if StreamViewport.isSinglePlainPiece(line.text) { slices[line.id] = nil }
    } else {
      let added = pieces.count - part - 1
      tail = (index + added, pieces.count - 1)
      toolPrefix?.output += added
    }
    rebuildOffsets(from: index)
    return true
  }

  private func prependOffsets(_ count: Int) -> Bool {
    guard count > 0, offsets.count > 1, offsets.count - 1 + count == rows.count,
      resizedRows.isEmpty else { return false }
    // The new prefix replaces the old pager. Retained rows move by
    // count - 1, even when a page omits its own pager.
    measuredRows.remove(0)
    if count > 1 { measuredRows.shift(startingAt: 1, by: count - 1) }
    let spans = rows.prefix(count).enumerated().map { i, row in
      let cached = heights[row.id]
      if cached != nil { measuredRows.insert(i) }
      return (cached ?? row.estimate) + gap(row)
    }
    offsets.replacePager(with: spans)
    total = offsets.end + footer
    return true
  }

  private func rebuildOffsets(from requested: Int = 0, pruning: Bool = false) {
    resizedRows.removeAll(keepingCapacity: true)
    let start = offsets.discardSuffix(from: requested)
    #if SCROLL_TEST
      if start == 0 && !rows.isEmpty { fullOffsetPasses += 1 }
      let began = ScrollProbe.now()
      defer { probe.offsets.append(ScrollProbe.ms(began)) }
    #endif
    // Only a full pass over loaded history can identify obsolete keys.
    // Short previews and incremental suffixes do not cover the whole chat.
    #if LEGACY_CORE
      let collect = false
    #else
      let collect = pruning && start == 0 && !heights.isEmpty && (!chat.codex || chat.historyReady)
    #endif
    if start == 0 { measuredRows = [] }
    else if let last = measuredRows.last, last >= start { measuredRows.remove(integersIn: start...last) }
    // Read fields in place. Remember the hits from this pass so clearing
    // a sparse cache doesn't need another scan of every unmeasured row.
    for i in start..<rows.count {
      let cached = heights[rows[i].id]
      if cached != nil { measuredRows.insert(i) }
      offsets.append((cached ?? rows[i].estimate) + gap(rows[i]))
    }
    total = offsets.end + footer
    if collect && measuredRows.count < heights.count { trimHeights(keeping: measuredRows) }
  }

  private func trimHeights(keeping indices: IndexSet) {
    guard !indices.isEmpty else {
      heights.removeAll()
      return
    }
    // Amortize a sweep over many replacements. Keep every live key and
    // release the backing storage as well as the obsolete row IDs.
    let count = indices.count
    guard heights.count - count > max(64, count / 4) else { return }
    var keep = [String: CGFloat](minimumCapacity: count)
    for i in indices {
      let id = rows[i].id
      keep[id] = heights[id]
    }
    heights = keep
  }

  // Defer geometry changes until the measurement pass ends. Two distant
  // reflows should not require reading every row between them.
  @discardableResult private func measure(_ height: CGFloat, at index: Int) -> Bool {
    let row = rows[index]
    let previous = heights.updateValue(height, forKey: row.id)
    if previous == nil { measuredRows.insert(index) }
    guard (previous ?? row.estimate) != height else { return false }
    resizedRows.append(index)
    return true
  }
  private func updateOffsets() {
    guard !resizedRows.isEmpty else { return }
    #if SCROLL_TEST
      let began = ScrollProbe.now()
      defer { probe.offsets.append(ScrollProbe.ms(began)) }
    #endif
    for i in resizedRows {
      let row = rows[i]
      offsets.set(i, span: (heights[row.id] ?? row.estimate) + gap(row))
    }
    resizedRows.removeAll(keepingCapacity: true)
    total = offsets.end + footer
  }
  private func gap(_ row: TimelineRow) -> CGFloat {
    if row.showsReplyFooter { return 8 }
    if case .reply(_, _, _, false, _) = row.content { return readingStyle.blockGap }
    if case .group(let group, _, _) = row.content {
      if row.joinedToNext { return group.rows.first?.text.isEmpty == true ? 6 : 0 }
      if group.rows.first?.kind == .user { return 8 }
      return group.rows.first?.kind == .tool ? 17 : 21
    }
    return 20
  }
  private func index(at y: CGFloat) -> Int { offsets.index(at: y) }
  private func anchor() -> Anchor? {
    guard !rows.isEmpty else { return nil }
    // A cached tab can receive clip bounds changes while hidden. Use
    // the last accepted scroll or layout, including its viewport height.
    let top = StreamViewport.readingTop(lastY, maximum: max(0, total - viewport.height))
    // Inserting Worked above a visible tool should not move it by the
    // height of the new header, even when the first visible row is older.
    if let id = inspectedTool?.id, let i = mounted[id]?.index, rows.indices.contains(i), rows[i].id == id {
      var mark = readingAnchor(at: i, top: top)
      mark.inspectingTool = true
      return mark
    }
    var i = index(at: top)
    if i + 1 < rows.count && (offsets[i + 1] - gap(rows[i]) <= top || rows[i].id == "earlier" || rows[i].id == "history-gap") {
      i += 1
    }
    return readingAnchor(at: i, top: top)
  }
  private func readingAnchor(at i: Int, top: CGFloat) -> Anchor {
    var mark = Anchor(id: rows[i].id, offset: top - offsets[i], indexHint: i, distanceFromEnd: rows.count - i,
      owner: chat.id)
    if case .group(let group, _, let landing) = rows[i].content,
      group.userIndex != nil, let user = group.rows.first, user.kind == .user {
      #if !LEGACY_PROMPT && !LEGACY_CORE
        let receipt = chat.promptReceipt
        if landing || preview == user.id || receipt?.local == user.id || receipt?.surrogate == user.id {
          mark.promptID = user.id
        }
      #else
        if landing { mark.promptID = user.id }
      #endif
    }
    return mark
  }
  private func edgeFingerprint(at start: Int, count: Int, trailing: Bool) -> Int? {
    // Leave room for two independent witnesses on the inside of the edge.
    guard count > 0, count <= Anchor.replacementLimit, start >= (trailing ? 2 : 0),
      rows.count - start >= count + (trailing ? 0 : 2) else { return nil }
    var hash = Hasher()
    for i in start..<(start + count) {
      guard rows[i].hashReadingEdge(into: &hash) else { return nil }
    }
    return hash.finalize()
  }
  private func preservingVisibleRows(_ source: Anchor?, footer: CGFloat,
    seen: Set<String>? = nil) -> Anchor? {
    guard var mark = source, mark.owner == chat.id, mark.neighbors.isEmpty,
      let i = mark.indexHint, rows.indices.contains(i), rows[i].id == mark.id
    else { return source }
    let top = offsets[i] + mark.offset
    // A partial row can be much shorter than its recorded disk offset.
    // Don't use subsequent, unrelated pages as its visible neighborhood.
    if mark.bookmarkKey != nil, i + 1 < offsets.count, top >= offsets[i + 1] - gap(rows[i]) {
      return source
    }
    if mark.id != "landing" { mark.sourceID = rows[i].sourceID }
    mark.wasTool = rows[i].isToolSummary
    // A short chat may contain just one replaced row and two stable IDs.
    // Keep the original span even if more history arrives before resolution.
    let count = max(0, min(Anchor.replacementLimit, rows.count - 2))
    mark.edgeCount = count
    mark.opening = i < count ? edgeFingerprint(at: 0, count: count, trailing: false) : nil
    mark.ending = rows.count - i <= count
      ? edgeFingerprint(at: rows.count - count, count: count, trailing: true) : nil
    let bottom = top + StreamViewport.readableHeight(viewport.height, footer: footer)
    func capture(_ j: Int, visible: Bool = true) {
      let id = rows[j].id
      guard id != "earlier", id != "landing", id != "phase" else { return }
      let sourceID = rows[j].sourceID
      if let seen, let sourceID, !seen.contains(sourceID) { return }
      let offset = StreamViewport.neighborOffset(top - offsets[j], height: viewport.height, footer: footer)
      mark.neighbors.append(.init(id: id, offset: offset, indexHint: j,
        distanceFromEnd: rows.count - j, visible: visible, sourceID: sourceID))
    }
    var j = i + 1
    while j < rows.count && offsets[j] < bottom {
      capture(j)
      j += 1
    }
    // A coalesced upward scroll can anchor the first measured row midway
    // down the viewport. Earlier visible rows can survive the same edit.
    var k = i - 1
    while k >= 0 && offsets[k + 1] - gap(rows[k]) > top {
      capture(k)
      k -= 1
    }
    // Count from the anchor, not the viewport edges. A run of five may
    // need the fifth ID on either side. Offscreen IDs are evidence only.
    while j < rows.count && j - i <= Anchor.replacementLimit {
      capture(j, visible: false)
      j += 1
    }
    // A five-row edit at index zero needs a second independent ID on
    // the right. It can confirm an edge, never extend the editable span.
    if mark.opening != nil, j == count + 1, j < rows.count {
      capture(j, visible: false)
    }
    while k >= 0 && i - k <= Anchor.replacementLimit {
      capture(k, visible: false)
      k -= 1
    }
    if mark.ending != nil, k == rows.count - count - 2, k >= 0 {
      capture(k, visible: false)
    }
    return mark
  }
  private func hintedIndex(_ id: String, offset: CGFloat, index: Int?, distance: Int) -> Int? {
    if let i = index, rows.indices.contains(i), rows[i].id == id { return i }
    if distance > 0, distance <= rows.count, rows[rows.count - distance].id == id {
      return rows.count - distance
    }
    // A turn can close in the same projection, removing its trailing badge.
    if distance > 1, distance - 1 <= rows.count, rows[rows.count - (distance - 1)].id == id {
      return rows.count - (distance - 1)
    }
    let local = self.index(at: y - offset)
    if rows.indices.contains(local), rows[local].id == id { return local }
    return nil
  }
  private func findIndex(_ mark: Anchor) -> Int? {
    if let i = hintedIndex(mark.id, offset: mark.offset, index: mark.indexHint,
      distance: mark.distanceFromEnd) { return i }
    return rows.firstIndex { $0.id == mark.id }
  }
  private func matchedNeighbors(_ mark: Anchor, tailGrowth: Int = 0) -> [Anchor.Match] {
    let candidates = mark.neighbors
    guard !candidates.isEmpty || mark.wasTool else { return [] }
    var positions = [Int?]()
    positions.reserveCapacity(candidates.count)
    var rank = [String: Int]()
    var shift: Int?
    for (j, item) in candidates.enumerated() {
      let distance = item.distanceFromEnd
      var i = hintedIndex(item.id, offset: item.offset, index: item.indexHint,
        distance: distance > 0 && distance <= rows.count ? distance + tailGrowth : distance)
      // Moving or splitting a block often shifts its neighbors together.
      // Probe one small window per snapshot, then verify each shifted ID.
      let old = item.indexHint
      if i == nil, rows.indices.contains(old) {
        if shift == nil {
          let nearby = max(0, old - 32)..<min(rows.count, old + 33)
          let found = nearby.first { rows[$0].id == item.id }
          shift = (found ?? old) - old
        }
        if let shift, shift != 0, rows.indices.contains(old + shift), rows[old + shift].id == item.id {
          i = old + shift
        }
      }
      positions.append(i)
      if i == nil { rank[item.id] = j }
    }
    // At most one additional pass, even if every old slot is stale.
    if !rank.isEmpty {
      var unresolved = rank.count
      for i in rows.indices {
        guard let j = rank[rows[i].id], positions[j] == nil else { continue }
        positions[j] = i
        unresolved -= 1
        if unresolved == 0 { break }
      }
    }
    var result: [Anchor.Match] = positions.indices.compactMap { j in positions[j].map { ($0, candidates[j]) } }
    // A tool can cease to be a group leader without being deleted. Keep
    // surviving visible rows first, then prefer the same tool in its new
    // summary to a guessed boundary. Never persist a list of tool IDs.
    guard mark.wasTool, mark.owner == chat.id, let id = mark.sourceID else { return result }
    let readable = StreamViewport.readableHeight(viewport.height, footer: footer)
    if result.contains(where: { $0.item.visible && $0.item.offset > -readable }) { return result }
    if let i = result.first(where: { rows[$0.index].containsNestedTool(id) })?.index
      ?? rows.indices.reversed().first(where: { rows[$0].containsNestedTool(id) }) {
      result.append((i, .init(id: rows[i].id, offset: mark.offset, indexHint: i,
        distanceFromEnd: rows.count - i, visible: true, sourceID: rows[i].sourceID)))
    }
    return result
  }
  private func survivingNeighbor(_ mark: Anchor, among matches: [Anchor.Match]) -> Anchor.Match? {
    let readable = StreamViewport.readableHeight(viewport.height, footer: footer)
    var left: Anchor.Match?, right: Anchor.Match?, fallback: Anchor.Match?
    for (i, item) in matches {
      guard rows.indices.contains(i), rows[i].id == item.id else { continue }
      // The composer may have grown since capture or while the preview was
      // on screen. Use a covered row only as boundary evidence.
      if item.visible && item.offset > -readable { return (i, item) }
      guard let old = mark.indexHint, old >= 0, mark.distanceFromEnd > 0,
        item.indexHint - old == mark.distanceFromEnd - item.distanceFromEnd else { continue }
      let delta = item.distanceFromEnd - mark.distanceFromEnd
      if delta > 0 && left == nil { left = (i, item) }
      if delta < 0 && right == nil { right = (i, item) }
      if (item.visible || delta == 1 || delta == -1) && fallback == nil { fallback = (i, item) }
    }
    func consecutive(_ edge: Anchor.Match, step: Int) -> Bool {
      let next = edge.index + step
      guard rows.indices.contains(next) else { return false }
      return matches.contains { index, item in
        index == next && item.indexHint == edge.item.indexHint + step
          && item.distanceFromEnd == edge.item.distanceFromEnd - step && rows[next].id == item.id
      }
    }
    // Both surviving IDs must agree on the displacement. A prepend or
    // a moved block is fine. Reversed or differently spaced edges are not.
    var replacement: Int?
    if let left, let right,
      right.index - left.index <= Anchor.replacementLimit + 1,
      right.index - left.index == left.item.distanceFromEnd - right.item.distanceFromEnd {
      replacement = left.index + (left.item.distanceFromEnd - mark.distanceFromEnd)
    } else if left == nil, let right, let opening = mark.opening, let old = mark.indexHint,
      old < mark.edgeCount, right.item.indexHint <= mark.edgeCount,
      consecutive(right, step: 1) {
      // Two consecutive right IDs and the same opening turns, roles and
      // content can establish the offset even after an earlier page arrived.
      let shift = right.index - right.item.indexHint
      if edgeFingerprint(at: shift, count: mark.edgeCount, trailing: false) == opening {
        replacement = shift + old
      }
    } else if right == nil, let left, let ending = mark.ending,
      mark.distanceFromEnd > 0, mark.distanceFromEnd <= mark.edgeCount,
      left.item.distanceFromEnd <= mark.edgeCount + 1, consecutive(left, step: -1) {
      // Use the two surviving left IDs to reconstruct the old end. New
      // messages may already follow it, so the current count is not a hint.
      let end = left.index + left.item.distanceFromEnd
      if edgeFingerprint(at: end - mark.edgeCount, count: mark.edgeCount, trailing: true) == ending {
        replacement = end - mark.distanceFromEnd
      }
    }
    if let i = replacement, rows.indices.contains(i) {
      let id = rows[i].id
      if id != "earlier", id != "landing", id != "phase" {
        return (i, .init(id: id, offset: mark.offset, indexHint: i,
          distanceFromEnd: rows.count - i, visible: true, sourceID: rows[i].sourceID))
      }
    }
    if let fallback { return fallback }
    // A deletion can bring the two confirmed edges together. Keep the
    // join in view using the preceding row's usual height clamp.
    if let left, let right, right.index == left.index + 1 { return left }
    return nil
  }
  private func promptIndex(_ id: String, mark: Anchor) -> Int? {
    var target = id
    #if !LEGACY_PROMPT && !LEGACY_CORE
      if let receipt = chat.promptReceipt, SourceText.identical(receipt.local, id),
        let echo = receipt.echo, stamp >= echo.revision {
        // A malformed replay can suppress the echoed group because a
        // different user row already owns the same ID. Never jump to it.
        if projectedUsers == nil, let last = chat.lines.lastIndex(where: { $0.id == echo.id }),
          chat.lines[..<last].contains(where: { $0.id == echo.id }) { return nil }
        target = echo.id
      }
    #endif
    func matches(_ i: Int) -> Bool {
      guard rows.indices.contains(i), case .group(let group, _, _) = rows[i].content,
        group.userIndex != nil, group.rows.count == 1, group.rows[0].kind == .user else { return false }
      return SourceText.identical(group.id, target)
    }
    if let i = mark.indexHint, matches(i) { return i }
    if let i = landingIndex, matches(i) { return i }
    if mark.distanceFromEnd > 0, mark.distanceFromEnd <= rows.count {
      let i = rows.count - mark.distanceFromEnd
      if matches(i) { return i }
    }
    return rows.indices.reversed().first { matches($0) }
  }

  private func locateAnchor(_ mark: Anchor, preview: Bool) -> (index: Int?, neighbor: Anchor.Neighbor?) {
    guard !rows.isEmpty else { return (nil, nil) }
    if let prompt = mark.promptID, mark.owner == chat.id {
      if let i = promptIndex(prompt, mark: mark) {
        if rows[i].id == mark.id, rows[i].sourceID == prompt { return (i, nil) }
        return (i, .init(id: rows[i].id, offset: mark.offset, indexHint: i,
          distanceFromEnd: rows.count - i, visible: true, sourceID: rows[i].sourceID))
      }
      // A later turn can reuse the animation host, never its reading anchor.
      let match = survivingNeighbor(mark, among: matchedNeighbors(mark))
      return (match?.index, match?.item)
    }
    // A shortening can erase every visible slice. Clamp to the same
    // reply's remaining end without opting the reader back into following.
    // An earlier visible piece or a different row gets the usual ID search.
    if let source = mark.sourceID, mark.owner == chat.id, let old = mark.indexHint,
      let (part, last) = removedPiece(mark.id, of: source) {
      let readable = StreamViewport.readableHeight(viewport.height, footer: footer)
      if mark.neighbors.allSatisfy({
        !$0.visible || $0.offset <= -readable || ($0.indexHint > old && $0.sourceID == source)
      }) {
        // A progress reply can shrink *before* another reply. Its old
        // starting position is only a hint. Verify the final ID and source.
        let tip = rows.count - (rows.last?.id == "phase" ? 2 : 1)
        for end in [old >= part ? old - (part - last) : tip, tip] {
          guard rows.indices.contains(end),
            case .reply(let line, _, _, true, _) = rows[end].content,
            SourceText.identical(line.id, source),
            SourceText.identical(rows[end].id, "a/\(source)/\(last)") else { continue }
          return (end, .init(id: rows[end].id, offset: mark.offset, indexHint: end,
            distanceFromEnd: rows.count - end, visible: true, sourceID: source))
        }
      }
    }
    let matches: [Anchor.Match]
    if preview, let hit = previewLookup, hit.id == mark.id, hit.owner == mark.owner,
      hit.index.map({ rows.indices.contains($0) && rows[$0].id == mark.id }) ?? true {
      if let i = hit.index { return (i, nil) }
      matches = hit.matches
    } else {
      if let i = findIndex(mark) {
        if preview { previewLookup = (mark.id, mark.owner, i, []) }
        return (i, nil)
      }
      matches = mark.owner == chat.id ? matchedNeighbors(mark) : []
      if preview { previewLookup = (mark.id, mark.owner, nil, matches) }
    }
    let match = survivingNeighbor(mark, among: matches)
    return (match?.index, match?.item)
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
    guard !resizedRows.isEmpty else { return }
    updateOffsets()
    ready = 0..<0
    invalidate(anchor: mark)
  }
  @discardableResult private func mount(_ i: Int, preparing: Bool = false,
    beforeUpdate: (Mounted) -> Void = { _ in }) -> Bool {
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
    let trace = FeedTrace.begin("Mount row")
    defer { FeedTrace.end("Mount row", trace) }
    var buffer: ParagraphBuffer?
    if deferredThrough == nil, let pending = paragraphBuffer,
      case .reply(let line, _, _, true, _) = row.content, pending.item == line.id {
      pending.stop()
      buffer = pending
      paragraphBuffer = nil
    } else if existing == nil, case .reply(_, _, let text, _, false) = row.content {
      buffer = paragraphPrefetch.take(id, text: text, width: width, style: readingStyle)
    }
    let disclose: () -> Void
    if row.isToolSummary { disclose = { [weak self] in self?.inspectTool(id) } }
    else { disclose = { [weak self] in self?.toggleWork(id) } }
    #if !LEGACY_CORE && !LEGACY_HISTORY_WINDOW
      let action: () -> Void
      if case .earlier = row.content {
        action = { [weak self] in
          Task { [weak self] in
            guard let owner = self?.chat, self?.browsingHistory == true else { return }
            let restore = id == "history-gap"
            await owner.readHistoryPage(restore: restore) { [weak self] in
              self?.canTrimHistory(restoring: restore) == true
            }
          }
        }
      } else { action = disclose }
    #else
      let action = disclose
    #endif
    let content = TimelineRowView(priority: scrollPriority, row: row, chat: chat, hover: messageHover, width: width,
      style: readingStyle, paragraphBuffer: buffer,
      disclose: action) { [weak self] h in
      self?.sizeChanged(id, h)
    }
    let host: NSHostingView<TimelineRowView>
    if let existing {
      host = existing.view
      beforeUpdate(existing)
      existing.reflow = nil
      existing.row = row
      existing.width = width
      host.rootView = content
      // A reused host can still report the outgoing tool layout during
      // updateNSView. Verify after SwiftUI has applied the new root.
      if case .group = row.content { remeasure(id) }
    // A prepared text container is installed in makeNSView. Updating
    // an old host in place may only invoke updateNSView.
    } else if buffer == nil, let reusedHost = takeJumpHost(for: row) {
      host = reusedHost
      host.layer?.removeAnimation(forKey: Self.revealKey)
      host.rootView = content
      mounted[id] = Mounted(row, host, width: width)
      // Commit the new TextKit document before using the intrinsic size.
      host.layoutSubtreeIfNeeded()
      remeasure(id)
    } else if preparing, buffer == nil, let kind = row.reuse, let spare = spares.removeValue(forKey: kind) {
      host = spare
      host.layer?.removeAnimation(forKey: Self.revealKey)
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
      if heights[id] == nil {
        heights[id] = row.estimate
        measuredRows.insert(i)
      }
      remeasure(id)
      return false
    }
    return measure(measured, at: i)
  }
  override func viewWillStartLiveResize() {
    interruptJump()
    super.viewWillStartLiveResize()
    resizingWindow = true
  }
  override func viewDidEndLiveResize() {
    super.viewDidEndLiveResize()
    resizingWindow = false
    prepareNearby()
  }
  override func layout() {
    super.layout()
    if viewport != contentView.bounds.size { submit(.viewport) }
  }

  // A row can be a single paragraph many screens tall. Holding a point
  // offset through a width or font change can move the text entirely out
  // of view. Keep the same character across a sequence of live resizes:
  // taking the new line's first glyph each time would creep backwards.
  #if LEGACY_READING_LINE || LEGACY_BOOKMARKS
    fileprivate struct ReadingLine {
      let section: Int, line: Int, character: Int, length: Int
      let inset: Double
    }
  #else
    fileprivate typealias ReadingLine = ReadingStore.Line
  #endif
  // The sample belongs only to this mounted block. Bookmarks and evicted
  // tabs retain the numeric ReadingLine, never any part of the reply.
  private struct ReadingSpot {
    var line: ReadingLine
    let sample: String?
    var tableRow: Int?

    init(line: ReadingLine, storage: NSTextStorage? = nil, table: Bool = false) {
      self.line = line
      guard let storage else { sample = nil; return }
      let raw = storage.mutableString
      var end = min(line.character + 24, raw.length)
      if end < raw.length, UTF16.isTrailSurrogate(raw.character(at: end)) { end -= 1 }
      sample = raw.substring(with: NSRange(location: line.character, length: end - line.character))
      // A wrapping table has one paragraph per cell. At the compact
      // threshold the same row becomes a single tab-delimited paragraph.
      if table {
        let style = storage.attribute(.paragraphStyle, at: line.character, effectiveRange: nil) as? NSParagraphStyle
        tableRow = (style?.textBlocks.first as? NSTextTableBlock)?.startingRow
      }
    }

    func character(in raw: NSString) -> Int? {
      let start = line.character
      guard let sample else { return raw.length == line.length ? start : nil }
      let length = sample.utf16.count
      if start <= raw.length - length, raw.compare(sample, options: .literal,
        range: NSRange(location: start, length: length)) == .orderedSame { return start }
      // Closing inline Markdown can remove delimiters before the reader.
      // Search only a small neighborhood, and reject ambiguous corrections.
      let lower = max(0, start - 64), upper = min(raw.length, start + 64 + length)
      guard upper - lower >= length else { return nil }
      let range = NSRange(location: lower, length: upper - lower)
      let hit = raw.range(of: sample, options: .literal, range: range)
      guard hit.location != NSNotFound,
        raw.range(of: sample, options: [.backwards, .literal], range: range) == hit else { return nil }
      return hit.location
    }
  }
  private func replyText<T>(in node: NSView, _ match: (SelectionView, ReplyPosition, NSLayoutManager) -> T?) -> T? {
    if let text = node as? SelectionView {
      guard let position = text.readingPosition, let layout = text.layoutManager else { return nil }
      return match(text, position, layout)
    }
    for child in node.subviews where !child.isHidden {
      if let result = replyText(in: child, match) { return result }
    }
    return nil
  }
  private func readingLine(_ mark: Anchor) -> ReadingLine? {
    guard let i = mark.indexHint, rows.indices.contains(i), rows[i].id == mark.id,
      let entry = mounted[mark.id], entry.row.matches(rows[i]) else { return nil }
    return readingSpot(mark, in: entry)?.line
  }
  private func readingSpot(_ mark: Anchor, in entry: Mounted) -> ReadingSpot? {
    guard !pinned, memoryPreview == nil, restorePosition == nil, saved == nil,
      mark.owner == chat.id, mark.offset > 0, case .reply = entry.row.content,
      SourceText.identical(mark.id, entry.row.id) else { return nil }
    if let cached = entry.reflow, abs(cached.offset - mark.offset) <= 0.5 { return cached.spot }
    let top = entry.view.frame.minY + mark.offset
    return replyText(in: entry.view) { text, position, layout in
      let bounds = text.convert(text.bounds, to: canvas)
      guard top >= bounds.minY, top < bounds.maxY, let container = text.textContainer,
        let storage = text.textStorage, storage.length > 0 else { return nil }
      let y = top - text.convert(text.textContainerOrigin, to: canvas).y
      if let rows = text.indexedRows {
        let row = rows.at(y: y)
        let character = rows.starts[row]
        guard character < storage.length else { return nil }
        let line = ReadingLine(section: position.section, line: position.line,
          character: character, length: storage.length, inset: y - rows.top(row))
        return ReadingSpot(line: line, storage: storage)
      }
      let glyph = layout.glyphIndex(for: NSPoint(x: text.isTable ? 14 : 0, y: y), in: container)
      guard layout.isValidGlyphIndex(glyph) else { return nil }
      var range = NSRange()
      // Compact table fragments include inter-row spacing except on the
      // first row. Anchor the text itself across both table layouts.
      let rect = text.isTable ? layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: &range)
        : layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &range)
      // TextKit can return the next cell for a point in a table's
      // vertical padding. Keep the distance to that first readable line.
      guard range.length > 0, (y >= rect.minY && y < rect.maxY)
        || (text.isTable && abs(y - rect.minY) <= 24) else { return nil }
      let character = layout.characterIndexForGlyph(at: range.location)
      // Unlike a first prose line, a table header has its own inset.
      guard character < storage.length, position.section != 0 || position.line != 0
        || character > 0 || text.isTable else { return nil }
      let line = ReadingLine(section: position.section, line: position.line,
        character: character, length: storage.length, inset: y - rect.minY)
      return ReadingSpot(line: line, storage: storage, table: text.isTable && text.tabularRows == 0)
    }
  }
  private func reflowOffset(_ spot: ReadingSpot, in entry: Mounted) -> CGFloat? {
    guard let height = heights[entry.row.id] else { return nil }
    let line = spot.line
    let host = entry.view
    host.setFrameSize(NSSize(width: width, height: height))
    host.layoutSubtreeIfNeeded()
    return replyText(in: host) { text, pos, layout in
      guard pos.section == line.section, pos.line == line.line,
        let storage = text.textStorage, storage.length > 0 else { return nil }
      let top = text.convert(text.textContainerOrigin, to: canvas).y - host.frame.minY
      if let row = spot.tableRow, text.tabularRows > row {
        let pitch = SelectionView.rowHeight
        return top + SelectionView.tableOffset(row) + min(line.inset, pitch - 1)
      }
      guard let character = spot.character(in: storage.mutableString),
        character >= 0, character < storage.length else { return nil }
      let adjusted: CGFloat
      if let rows = text.indexedRows {
        let row = rows.at(character: character)
        let height = rows.top(row + 1) - rows.top(row)
        adjusted = top + rows.top(row) + min(line.inset, height - 1)
      } else {
        let glyph = layout.glyphIndexForCharacter(at: character)
        guard layout.isValidGlyphIndex(glyph) else { return nil }
        let rect = text.isTable ? layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
          : layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        adjusted = top + rect.minY + min(line.inset, max(0, rect.height - 1))
      }
      let next = ReadingLine(section: line.section, line: line.line,
        character: character, length: storage.length, inset: line.inset)
      var cached = spot
      if spot.sample == nil || text.isTable {
        cached = ReadingSpot(line: next, storage: storage, table: text.isTable && text.tabularRows == 0)
      } else {
        cached.line = next
      }
      entry.reflow = (cached, adjusted)
      return adjusted
    }
  }

  private func layoutRows(anchor initial: Anchor?, ahead: Int? = nil) {
    guard !layingOut, !presentationHidden, contentView.bounds.width > 50,
      contentView.bounds.height > 1
    else { return }
    #if STREAM_TEST
      layoutPasses += 1
    #endif
    layingOut = true
    let trace = FeedTrace.begin("Layout rows")
    defer { FeedTrace.end("Layout rows", trace) }
    defer { layingOut = false }
    // The projected total may already include a new reply or footer.
    let previousMaximum = max(0, canvas.frame.height - viewport.height)
    let resized = viewport != contentView.bounds.size
    viewport = contentView.bounds.size
    let viewH = viewport.height
    let next = ReadingPreferences.shared.style
    let column = min(next.column, floor(contentView.bounds.width - 48))
    let restyle = readingStyle != next
    if restyle {
      readingStyle = next
      for entry in mounted.values { entry.width = -1 }
    }
    if width != column || restyle {
      discardParagraph(resizing: true)
      paragraphPrefetch.reset()
      lastPrefetch = nil
      discardSpares()
      ready = 0..<0
      width = column
      heights.removeAll()
      pendingSizes.removeAll()
      // Restore only measured spans in place. Copying a snapshot would
      // clone the full Fenwick storage on the first write of every frame.
      // Style changes affect all gaps. A dense cache also favors a linear pass.
      if restyle || rows.isEmpty || offsets.count != rows.count ||
        (measuredRows.count > 1024 && measuredRows.count > rows.count / 8) {
        rebuildOffsets()
      } else if !measuredRows.isEmpty {
        for i in measuredRows {
          offsets.set(i, span: rows[i].estimate + gap(rows[i]))
        }
        measuredRows = []
        total = offsets.end + footer
      }
    }
    var anchor = memoryPreview ?? initial
    var previewMark: Anchor?
    // Restore synchronously on the first projection containing the target.
    // Until then show the newest available page, never an estimated gap.
    if ahead == nil, var mark = restorePosition, let i = locateAnchor(mark, preview: true).index,
      rows[i].id == mark.id || settlingPreview {
      restorePosition = nil
      scannedPages.removeAll()
      #if !LEGACY_BOOKMARKS
        if currentBookmark(mark) {
          pinned = false
          if mark.neighbors.isEmpty { mark.indexHint = i }
          anchor = mark
          #if !LEGACY_CORE
            if !chat.historyReady { previewMark = mark }
          #endif
          notify()
        }
      #endif
    }
    let match = anchor.map {
      locateAnchor($0, preview: $0.sourceID != nil || $0.bookmarkKey != nil || memoryPreview != nil || saved != nil)
    }
    let target = match?.index
    // A replacement or surviving neighbor owns different text. Only the
    // original row may use a UTF-16 position from before remounting.
    var spot = match?.neighbor == nil ? anchor?.line.map { ReadingSpot(line: $0) } : nil
    #if !LEGACY_CORE && !LEGACY_BOOKMARKS
      var movedMark = match?.neighbor != nil || spot != nil ? anchor : nil
    #endif
    if let neighbor = match?.neighbor {
      let offset = StreamViewport.neighborOffset(neighbor.offset, height: viewH, footer: footer)
      anchor = Anchor(id: neighbor.id, offset: offset, indexHint: target, owner: chat.id)
    }
    if target != nil && pinned && memoryPreview != nil {
      pinned = false
      notify()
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
      let stop = min(started + budget, prefetchFrame.stop)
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
          CACurrentMediaTime() < stop else { break }
        i += up ? -1 : 1
      }
      updateOffsets()
    }
    var top: CGFloat = 0
    var first = 0
    var last = 0
    if !rows.isEmpty {
      if ahead == nil, !resized, !restyle, let destination = pinned ? rows.indices.last : target {
        prepareJump(to: destination)
      }
      defer { if !jumpHosts.isEmpty { jumpHosts.removeAll() } }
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
      if !pinned, let target {
        // Capture the old TextKit document only if this very host will
        // change. Ordinary scrolling, prefetch and other rows bypass it.
        let changed = mount(target) { entry in
          guard spot == nil, match?.neighbor == nil, let anchor else { return }
          spot = self.readingSpot(anchor, in: entry)
        }
        if changed { updateOffsets() }
      }
      var offset = anchor?.offset ?? 0
      // Reveal newly opened output above the composer once. Later batches
      // can grow beneath the reader without moving the command again.
      if let tool = inspectedTool, let before = tool.beforeExpansion, anchor?.id == tool.id,
        let height = heights[tool.id], height > before {
        let bottom = StreamViewport.readableHeight(viewH, footer: footer) - 12
        offset = max(offset, min(-62, height - bottom))
        inspectedTool?.beforeExpansion = nil
      }
      if let spot, let target, let id = anchor?.id, SourceText.identical(id, rows[target].id),
        let entry = mounted[id], let adjusted = reflowOffset(spot, in: entry) {
        #if !LEGACY_CORE && !LEGACY_BOOKMARKS
          if abs(offset - adjusted) > 0.5 { movedMark = anchor }
        #endif
        offset = adjusted
      }
      while true {
        let position = target.map { i in
          let height = heights[rows[i].id] ?? rows[i].estimate
          return offsets[i] + min(offset, max(0, height - 1))
        }
        top = pinned ? maximum : min(maximum, max(0, position ?? y))
        first = index(at: top)
        last = index(at: top + viewH)
        var changed = false
        // A cold jump may land on a table taller than the estimate. Stop
        // at the measured viewport edge and let the next pass verify it.
        var bottom: CGFloat = 0
        for i in first...last {
          if mount(i), !changed {
            changed = true
            bottom = offsets[i]
          }
          if changed {
            bottom += (heights[rows[i].id] ?? rows[i].estimate) + gap(rows[i])
            if bottom > top + viewH { break }
          }
        }
        if !changed { break }
        updateOffsets()
      }
    }
    let size = CGSize(width: contentView.bounds.width, height: max(viewH, total))
    let originBeforeResize = y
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
        x: floor((size.width - width) / 2),
        y: offsets[i], width: width,
        height: h)
      // An estimate above the viewport moved every row equally. A translation
      // doesn't need to invalidate each hosted SwiftUI view's layout.
      let current = entry.view.frame
      if current.size != f.size { entry.view.frame = f }
      else if current.origin != f.origin { entry.view.setFrameOrigin(f.origin) }
    }
    let distant = !ready.isEmpty && (last < ready.lowerBound || first >= ready.upperBound)
    ready = low..<high
    let largeJump = (pinned || distant) && retiring.isEmpty && mounted.count - kept >= 6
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
    // Resizing the document can shift a fractional clip origin by half a
    // point on each prefetch. Restore the exact interior anchor before that
    // rounding accumulates. Leave elastic scrolling at either edge to AppKit.
    let shifted = y != originBeforeResize && y != top && top > 0 && top < maximum
    if shifted || StreamViewport.needsLayoutScroll(from: y, to: top, previousMaximum: previousMaximum, maximum: maximum) {
      contentView.scroll(to: NSPoint(x: 0, y: top))
    }
    lastY = y
    // Keep the in-memory and disk intentions separate. A nonempty preview
    // may omit a row, or show it but clamp its requested scroll position.
    if !rows.isEmpty {
      #if !LEGACY_CORE
        if chat.codex && !chat.historyReady {
          if let saved, saved.owner == chat.id { memoryPreview = saved }
          if var previewMark, let target,
            previewMark.line != nil || maximum == 0 || abs(y - offsets[target] - previewMark.offset) > 0.5 {
            // Only a verified preview can lend row identities to a disk
            // bookmark. Capture the requested origin, not the clamped y.
            if previewMark.neighbors.isEmpty {
              previewMark.owner = chat.id
              previewMark.indexHint = target
              previewMark.distanceFromEnd = rows.count - target
            }
            restorePosition = preservingVisibleRows(previewMark, footer: footer)
          }
        } else {
          memoryPreview = nil
        }
      #endif
      saved = nil
    }
    // A short turn can fit until the first reply arrives. Release the
    // hold on close or completion, following only if still at the end.
    var resume = maximum == 0
    if let id = inspectedTool?.id {
      if chat.running, let key = mounted[id]?.row.sourceID, Timeline.memory(chat.id).expanded.contains(key) {
        resume = false
      } else {
        inspectedTool = nil
        resume = abs(y - maximum) < 1
      }
    }
    if !rows.isEmpty && !pinned && resume {
      pinned = true
      notify()
    }
    #if !LEGACY_CORE && !LEGACY_BOOKMARKS
      // Replacement or reflow can move the viewport without a scroll event. Retire
      // only the exact bookmark we just repaired, never a cleared or newer
      // one. Save the actual top after layout, not the fallback's offset.
      if let movedMark, !pinned, chat.historyReady, restorePosition == nil,
        canRepair(movedMark) {
        persistReading()
      }
    #endif
    onMetrics?(StreamViewport.readingTop(y, maximum: maximum), maximum, viewH)
    #if !LEGACY_CORE && !LEGACY_HISTORY_WINDOW
      approachHistoryGap()
    #endif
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
    var candidates = [(id: String, text: String)]()
    for step in 0..<16 {
      let i = up ? start - step : start + step
      guard rows.indices.contains(i), candidates.count < 5 else { break }
      if case .reply(_, _, let text, _, false) = rows[i].content { candidates.append((rows[i].id, text)) }
    }
    if !candidates.isEmpty { RichReply.prefetch(candidates.map(\.text), owner: self) }
    if !resizingWindow { paragraphPrefetch.prepare(candidates, width: width) }
  }

  private func prepareNearby() {
    guard !awaitingPrefetch, preparing == nil || waitingForIdle, !ready.isEmpty, let window,
      !presentationHidden, !resizingWindow || inMotion, candidate(moving: false) != nil
    else { return }
    let moving = inMotion
    let wait = moving && candidate(moving: true) == nil
    if !wait, let start = candidate(moving: moving) { prefetchMarkdown(at: start) }
    if preparing != nil {
      if wait { return }
      preparing?.cancel()
      preparing = nil
    }
    waitingForIdle = wait
    if !wait, window.isVisible {
      awaitingPrefetch = true
      prefetchClock.bind(self)
      prefetchClock.schedulePrefetch { [weak self] deadline in
        self?.awaitingPrefetch = false
        self?.runPrefetch(deadline: deadline)
      }
      return
    }
    // Idle reversals and offscreen windows don't need to wake a display.
    let urgent = moving && !wait
    let delay = wait ? 100 : (urgent ? 1 : 4)
    preparing = Task { [weak self] in
      do {
        try await Task.sleep(for: .milliseconds(delay), tolerance: urgent ? .zero : nil)
      } catch { return }
      guard !Task.isCancelled, let self else { return }
      self.preparing = nil
      if wait { self.prepareNearby() }
      else { self.runPrefetch(deadline: nil) }
    }
  }

  private func runPrefetch(deadline: CFTimeInterval?) {
    guard window != nil, !presentationHidden, !resizingWindow || inMotion else { return }
    guard candidate(moving: inMotion) != nil else {
      prefetchFrame = PrefetchFrame()
      if inMotion { prepareNearby() }
      return
    }
    guard prefetchFrame.admit(deadline: deadline, now: CACurrentMediaTime()) else {
      prepareNearby()
      return
    }
    submit(.prefetch)
  }
  private var returnMomentum = ReturnMomentum()
  // Overriding scrollWheel opts the class out by default. We only filter
  // residual momentum after a jump. AppKit still owns all scrolling and
  // row updates follow the clip bounds, not the number of input events.
  override class var isCompatibleWithResponsiveScrolling: Bool { true }

  override func scrollWheel(with event: NSEvent) {
    let trace = FeedTrace.begin("Wheel input")
    defer { FeedTrace.end("Wheel input", trace) }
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
    if !event.phase.intersection([.mayBegin, .began, .changed]).isEmpty || event.phase.isEmpty {
      interruptJump()
    }
    super.scrollWheel(with: event)
  }
  private func pinToLatest() {
    findRevision &+= 1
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
    guard window != nil, !presentationHidden, !chat.ended,
      let state = latestState, state.chat === chat, state.returnControl?.scroll === self
    else { return false }
    #if !LEGACY_SHARED_ARRIVAL
      chat.clearSharedArrival()
    #endif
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
    guard !layingOut, !movingClip, clip === contentView, !rows.isEmpty, window != nil,
      !presentationHidden, abs(lastY - y) > 0.1
    else { return }
    // Keep tracking the physical origin through rubber-banding. Only a
    // change of reading position can cancel a seek or update the bookmark.
    let action = StreamViewport.scrollAction(from: lastY, to: y, maximum: maximum,
      canResumeFollowing: !pinned && restorePosition == nil && memoryPreview == nil && locateRequest == nil)
    if action == .move {
      interruptJump()
      submit(.scroll)
    } else {
      lastY = y
      #if !LEGACY_CORE
        if action == .pullEarlier { queueOlder() }
      #endif
    }
  }
  private func applyScroll() {
    guard !rows.isEmpty else { return }
    inspectedTool = nil
    findRevision &+= 1
    if restorePosition != nil || memoryPreview != nil || locateRequest != nil { cancelSeek() }
    (superview as? FeedContainer)?.accessory.dismiss()
    let now = CACurrentMediaTime()
    scrollStep = StreamViewport.readingDistance(from: lastY, to: y, maximum: maximum)
    scrollPriority.record(step: scrollStep, at: now, previous: lastScroll)
    lastScroll = now
    towardsTop = y < lastY
    lastY = y
    let bottom = StreamViewport.followsTail(afterScrollTo: y, maximum: maximum)
    if bottom != pinned {
      pinned = bottom
      notify()
    }
    let top = StreamViewport.readingTop(y, maximum: maximum)
    // Avoid writing a clamped origin back into AppKit during elastic scrolling.
    if !ready.isEmpty && viewport == contentView.bounds.size
      && ready.contains(index(at: top)) && ready.contains(index(at: top + viewport.height))
    {
      onMetrics?(top, maximum, viewport.height)
      prepareNearby()
    } else {
      var mark = reading
      // When entering estimated rows above the viewport, hold the first
      // already measured row fixed to the finger, not an estimated origin.
      if towardsTop, !ready.isEmpty, !pinned, y > 0 {
        let i = ready.lowerBound
        let readable = StreamViewport.readableHeight(viewport.height, footer: footer)
        if y < offsets[i], offsets[i] < y + readable {
          mark = readingAnchor(at: i, top: top)
        }
      }
      invalidate(anchor: mark)
    }
    #if !LEGACY_CORE
      let distance = historyPrefetch.distance(up: towardsTop && !pinned ? scrollStep : 0,
        height: viewport.height, at: lastScroll)
      if pinned || !towardsTop || y >= distance { queuedOlder = nil }
      else { queueOlder(within: distance) }
      #if !LEGACY_HISTORY_WINDOW
        approachHistoryGap()
      #endif
    #endif
  }

  #if !LEGACY_CORE && !LEGACY_HISTORY_WINDOW
    private var historyGapIndex: Int?
    private var gapScheduled = false

    private var browsingHistory: Bool {
      window != nil && !presentationHidden && latestState != nil && !chat.ended
        && locateRequest == nil && restorePosition == nil && memoryPreview == nil
    }

    private func canTrimHistory(restoring: Bool) -> Bool {
      guard browsingHistory, !pinned else { return false }
      let pages = chat.historyWindow
      guard let first = restoring ? pages.lastPage : pages.secondPage,
        let i = rows.firstIndex(where: { $0.id == "m/" + first }), i < offsets.count else { return false }
      return restoring ? y >= offsets[i] : y + viewport.height <= offsets[i]
    }

    private var distanceToGap: CGFloat? {
      guard let i = historyGapIndex, rows.indices.contains(i), rows[i].id == "history-gap",
        i < offsets.count, chat.historyWindow.gap != nil, !chat.loadingOlder, browsingHistory
      else { return nil }
      return offsets[i] - y
    }

    // Do not mutate the model during layout. Revalidate after a jump,
    // tab switch, search, or change of direction in the same event loop.
    private func approachHistoryGap() {
      guard !gapScheduled, let distance = distanceToGap,
        pinned || distance <= viewport.height * 2 else { return }
      gapScheduled = true
      Task { [weak self] in
        guard let self else { return }
        gapScheduled = false
        guard let distance = distanceToGap else { return }
        if pinned || distance < -44 {
          chat.returnToRecentHistory()
        } else if distance <= viewport.height * 2, chat.gapError.isEmpty, !towardsTop || distance <= viewport.height {
          await chat.readHistoryPage(restore: true) { [weak self] in
            self?.canTrimHistory(restoring: true) == true
          }
        }
      }
    }
  #endif

  #if !LEGACY_CORE
    private func queueOlder(within distance: CGFloat = HistoryPrefetch.edge) {
      guard locateRequest == nil, restorePosition == nil, memoryPreview == nil,
        !chat.earlier.isEmpty, chat.olderError.isEmpty, !chat.loadingOlder, chat.ready, chat.historyReady
      else { return }
      // A scroll burst may enqueue several callbacks before the first
      // page starts. Keep just the most recent intent for this feed.
      let scheduled = queuedOlder != nil
      queuedOlder = (chat.sessionID, chat.earlier, distance)
      if !scheduled {
        Task { [weak self] in
          guard let owner = self?.takeOlderRequest() else { return }
          let start = CACurrentMediaTime()
          #if LEGACY_REPLY_BATCH
            let cursor = owner.earlier
            _ = await owner.older()
            guard owner.olderError.isEmpty, !SourceText.identical(cursor, owner.earlier) else { return }
          #elseif LEGACY_HISTORY_WINDOW
            guard await owner.older() else { return }
          #else
            guard await owner.readHistoryPage(restore: false, mayTrim: { [weak self] in
              self?.canTrimHistory(restoring: false) == true
            }) else { return }
          #endif
          self?.historyPrefetch.recordLoad(CACurrentMediaTime() - start)
        }
      }
    }

    // A jump, a search or a tab switch wins until the request starts.
    // Do not retain the view or cancel a page already accepted by Chat.
    private func takeOlderRequest() -> Chat? {
      guard let request = queuedOlder else { return nil }
      queuedOlder = nil
      guard window != nil, !presentationHidden, latestState != nil,
        (!pinned || maximum == 0), y < request.distance, locateRequest == nil, restorePosition == nil,
        memoryPreview == nil, chat.ready, chat.historyReady, chat.olderError.isEmpty, !chat.loadingOlder,
        SourceText.identical(request.session, chat.sessionID),
        SourceText.identical(request.cursor, chat.earlier) else { return nil }
      return chat
    }
  #endif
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
  @Published private(set) var restoring = false
  private var scheduled = false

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
    guard !scheduled, pending != (scroll?.deferredThrough != nil)
      || restoring != (scroll?.canCancelRestore == true) else { return }
    scheduled = true
    // Publish outside updateNSView. Resolve the owner at delivery time,
    // since the previous feed can be dismantled after its replacement binds.
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.scheduled = false
      let value = self.scroll?.deferredThrough != nil
      if self.pending != value { self.pending = value }
      let restore = self.scroll?.canCancelRestore == true
      if self.restoring != restore { self.restoring = restore }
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

  // A delayed local scan can still update its count after the reader
  // scrolls, jumps to latest or switches chats. Only move the same feed.
  @MainActor struct FindPosition {
    private weak var view: FeedScroll?
    private let revision: Int
    init(_ chat: Chat) {
      let feed = Timeline.feeds.object(forKey: chat.id as NSUUID)
      view = feed
      revision = feed?.findRevision ?? 0
    }
    var current: Bool {
      guard let view, revision == view.findRevision else { return false }
      return Timeline.feeds.object(forKey: view.chat.id as NSUUID) === view
    }
  }

  struct FindRequest {
    let locator: TranscriptLocator
    let failed: @MainActor () -> Void
  }
  private static var pendingFind = [UUID: FindRequest]()
  private static let feeds = NSMapTable<NSUUID, FeedScroll>(keyOptions: .strongMemory, valueOptions: .weakMemory)
  static func findSelection(_ view: SelectionView, in chat: Chat) -> TranscriptMatches.Selection? {
    guard let feed = feeds.object(forKey: chat.id as NSUUID), feed.chat === chat else { return nil }
    return feed.findSelection(view)
  }
  static func reveal(_ hit: TranscriptMatches.Hit, query: String, in chat: Chat) -> Bool {
    guard let feed = feeds.object(forKey: chat.id as NSUUID), feed.chat === chat else { return false }
    return feed.reveal(hit, query: query)
  }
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
  fileprivate static var selections = [UUID: FeedScroll.ReplySelection]()
  // Mount, navigation and page activation can all queue a focus change in
  // the same pass. A pending reply selection or newer text responder wins.
  static func canResumeFocus(_ chat: Chat, in window: NSWindow) -> Bool {
    chat.acceptsComposerInput && selections[chat.id] == nil && !(window.firstResponder is NSTextView)
      && window.attachedSheet == nil && NSApp.modalWindow == nil
      && (NSApp.keyWindow == nil || NSApp.keyWindow === window)
  }
  static func remember(_ view: FeedScroll) {
    // A delayed detach can come after trim has already dropped this tab.
    if view.chat.ended { states[view.chat.id] = nil }
    positions[view.chat.id] = view.chat.ended ? nil : view.remembered
  }
  static func trim(_ ids: Set<UUID>) {
    states = states.filter { ids.contains($0.key) }
    positions = positions.filter { ids.contains($0.key) }
    selections = selections.filter { ids.contains($0.key) }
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
  var sidebarWidth: CGFloat = 0
  var finding = false
  var notices: ReplyNotices? = nil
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
    private var activation = 0

    // Route only to the active page. The other hosting views keep their own
    // scroll state and can still be alive when the selection changes.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
      let keys: NSEvent.ModifierFlags = [.command, .option, .shift, .control]
      guard event.type == .keyDown, event.keyCode == 125,
        event.modifierFlags.intersection(keys) == [.command, .option],
        let window, event.window === window, window.attachedSheet == nil,
        let page = pages.last, page.rootView.chat === currentModel?.chat,
        let feed = page.feed, feed.chat === page.rootView.chat,
        feed.reading != nil || feed.canCancelRestore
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
      if changed {
        activation &+= 1
        if let old = pages.last, !old.rootView.chat.ended, let text = window?.firstResponder as? SelectionView,
          let saved = old.feed?.captureSelection(text) {
          Timeline.selections[old.rootView.chat.id] = saved
        }
        pages.last?.isHidden = true
      }
      for page in pages where page.rootView.chat.ended { page.removeFromSuperview() }
      pages.removeAll { $0.rootView.chat.ended }
      let page: Page
      let make = {
        Conversation(
          chat: chat, collapsed: state.collapsed, meter: state.model.meter,
          sidebarWidth: state.sidebarWidth, finding: state.finding,
          notices: state.notices)
      }
      if let i = pages.firstIndex(where: { $0.rootView.chat === chat }) {
        page = pages.remove(at: i)
        if page.rootView.collapsed != state.collapsed || page.rootView.finding != state.finding {
          page.rootView = make()
        }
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
        DispatchQueue.main.async { [weak self, weak page, activation] in
          guard let self, self.activation == activation, let page,
            self.pages.last === page, self.currentModel?.chat === chat,
            !chat.ended, !page.isHiddenOrHasHiddenAncestor, let w = page.window else { return }
          let selection = Timeline.selections.removeValue(forKey: chat.id)
          if let input = w.firstResponder as? NSTextView, input.hasMarkedText() { return }
          ProjectMode.restore(chat)
          // A field, explicit ⌘L or fresh selection can win before this block.
          guard !page.rootView.finding, Timeline.canResumeFocus(chat, in: w) else { return }
          if let selection, page.feed?.restoreSelection(selection) == true { return }
          _ = MessageView.focus(chat, in: page)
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
