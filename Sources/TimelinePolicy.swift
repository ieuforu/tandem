import Foundation

// Pure Swift: both scroll adapters can use the same policy, in points.
// A partially visible Markdown block can reflow above the insertion point;
// freeze only when the entire mutable block is below the viewport.
enum StreamViewport {
  static func readableHeight(_ height: CGFloat, footer: CGFloat) -> CGFloat {
    max(0, height - max(0, footer))
  }

  static func readingTop(_ y: CGFloat, maximum: CGFloat) -> CGFloat {
    max(0, min(y, maximum))
  }

  // The elastic part of a step crosses no rows and shouldn't inflate
  // the velocity estimate when the gesture reverses at an edge.
  static func readingDistance(from previous: CGFloat, to y: CGFloat, maximum: CGFloat) -> CGFloat {
    abs(readingTop(y, maximum: maximum) - readingTop(previous, maximum: maximum))
  }

  // Measuring or prefetching rows during a bounce must leave the native
  // spring alone. A changed bottom or a different anchor still needs a move.
  static func needsLayoutScroll(from y: CGFloat, to target: CGFloat,
    previousMaximum: CGFloat, maximum: CGFloat) -> Bool {
    guard abs(target - y) > 0.5 else { return false }
    if y < 0 && target == 0 { return false }
    if y > maximum && target == maximum && previousMaximum == maximum { return false }
    return true
  }

  // A small reversal near the bottom is still reading. Give the stream
  // control only at the edge, allowing for subpixel rounding in AppKit.
  static func followsTail(afterScrollTo y: CGFloat, maximum: CGFloat) -> Bool {
    maximum - y < 0.5
  }

  enum ScrollAction { case move, pullEarlier, bounce }

  // AppKit reports every step of an elastic overscroll as a bounds change.
  // A short preview can bounce at either end before its bookmark is loaded.
  static func scrollAction(from previous: CGFloat, to y: CGFloat, maximum: CGFloat,
    canResumeFollowing: Bool) -> ScrollAction {
    if readingDistance(from: previous, to: y, maximum: maximum) > 0 { return .move }
    if y < 0 && y < previous { return .pullEarlier }
    // A resize may have clamped an unpinned reader to the bottom. A
    // deliberate push past that edge should still resume following.
    if canResumeFollowing && maximum > 0 && y > maximum && y > previous { return .move }
    return .bounce
  }

  // Offsets are viewport top minus row top. A row starting at the
  // composer's upper edge is fully covered, even in a tall scroll view.
  static func neighborOffset(_ offset: CGFloat, height: CGFloat, footer: CGFloat) -> CGFloat {
    let readable = readableHeight(height, footer: footer)
    return offset <= -readable ? 0 : offset
  }

  static func shouldDefer(distanceBelow: Double, following: Bool, deferred: Bool) -> Bool {
    // In the 80–160 pt band retain the previous state, so a stationary
    // reader doesn't trigger a catch-up every other batch.
    !following && distanceBelow > (deferred ? 80 : 160)
  }

  // Time in seconds for a single speculative pass. A run of short rows
  // can consume several hosts per wheel event. If the measured edge is
  // less than four such steps away, amortize the next layout over a batch.
  // Treat jumps larger than half a screen as seeks, not sustained speed.
  static func prefetchBudget(moving: Bool, remaining: Double, step: Double, height: Double) -> Double {
    guard moving else { return 0.0025 }
    guard step > 0, step <= height * 0.5, remaining < min(height * 0.8, step * 4) else {
      return 0.001
    }
    return 0.003
  }
}

// Speculative mounts run after the visible work. Keep 1 ms for commit
// and at least half of the remaining slack for AppKit and other clients.
// Admission is per display tick, never retried in the same run-loop pass.
struct PrefetchFrame {
  private var skipped = 0
  private(set) var stop: TimeInterval = .infinity

  mutating func admit(deadline: TimeInterval?, now: TimeInterval) -> Bool {
    guard let deadline, deadline.isFinite else {
      // The fallback timer has no display deadline. Keep the distance cap.
      self = PrefetchFrame()
      return true
    }
    let allowance = (deadline - now - 0.001) * 0.5
    if allowance < 0.0005 {
      stop = now
      if skipped < 2 {
        skipped += 1
        return false
      }
      // A stream of late ticks must not drain the runway entirely. Admit
      // one indivisible mount, with no time for a second speculative row.
    } else {
      stop = now + allowance
    }
    skipped = 0
    return true
  }
}

// Each feed learns the time to fetch one page. Only consecutive upward
// steps predict a fling. A jump can still trigger paging at the usual edge.
struct HistoryPrefetch {
  static let edge: CGFloat = 260
  private var lastUp: TimeInterval?
  private var speed: CGFloat = 0
  private var latency: TimeInterval = 0.20

  mutating func recordLoad(_ seconds: TimeInterval) {
    latency = (latency + min(0.45, max(0.06, seconds))) / 2
  }

  mutating func stop() {
    lastUp = nil
    speed = 0
  }

  mutating func distance(up step: CGFloat, height: CGFloat, at now: TimeInterval) -> CGFloat {
    guard step > 0, step <= height * 0.5 else { stop(); return Self.edge }
    defer { lastUp = now }
    guard let lastUp, now > lastUp, now - lastUp <= 0.10 else {
      speed = 0
      return Self.edge
    }
    // AppKit can deliver several bounds changes in the same frame.
    let sample = step / max(now - lastUp, 1.0 / 120)
    speed = speed == 0 ? sample : (speed + sample) / 2
    // Leave a little time for layout after the page arrives.
    return max(Self.edge, min(height * 1.5, 1_800, speed * (latency + 0.05)))
  }
}

// Lifting a finger finishes the touch phase before momentum begins. Keep
// the jump in effect across that boundary, but never across a new gesture.
struct ReturnMomentum {
  enum Event { case direct, lifted, momentum, momentumEnded }
  private var last: Double?
  var active: Bool { last != nil }

  mutating func jump(at now: Double) { last = now }
  mutating func consume(_ event: Event, at now: Double) -> Bool {
    // A nested scroll view or a window change can take the final event.
    // Expire after a gap, not after a fixed duration of continuous inertia.
    guard let previous = last, now - previous <= 0.25 else {
      last = nil
      return false
    }
    switch event {
    case .direct:
      last = nil
      return false
    case .lifted:
      last = now
      return false
    case .momentum:
      last = now
      return true
    case .momentumEnded:
      last = nil
      return true
    }
  }
}

// A projection is a snapshot of the latest model, not a list of deltas.
// Reentrant requests of each kind can therefore be coalesced without dropping
// any agent event. Views and prefetch indices are resolved at commit time.
struct TimelineWork: OptionSet, Sendable {
  let rawValue: UInt8
  static let content = Self(rawValue: 1)
  static let scroll = Self(rawValue: 2)
  static let viewport = Self(rawValue: 4)
  static let measurement = Self(rawValue: 8)
  static let prefetch = Self(rawValue: 16)
}

extension StreamViewport {
  // Match the short-text condition in appendVerified. This applies only to
  // settled messages; a live reply still needs its incremental scanner.
  static func isSinglePlainPiece(_ text: String) -> Bool {
    let bytes = text.utf8
    return bytes.count <= 480 && !bytes.contains(UInt8(ascii: "|"))
      && !bytes.contains(UInt8(ascii: "`")) && !bytes.contains(UInt8(ascii: "~"))
  }
}

// The in-conversation finder searches loaded messages only. Retain ranges
// and row identities, never snapshots of the transcript between scans.
struct TranscriptMatches: Sendable {
  struct Selection: Sendable {
    let term: String, id: String
    let offset: Int?
  }
  struct Excerpt {
    let before: String, match: String, after: String
  }
  struct Hit: Sendable {
    let id: String
    let row: Int
    let range: NSRange

    // A live edit can change UTF-16 positions without changing the row ID.
    // Translate to the Markdown splitter's UTF-8 offset only at reveal.
    func byteOffset(in text: String, query: String) -> Int? {
      guard let found = verified(in: text, query: query) else { return nil }
      return text.utf8.distance(from: text.startIndex, to: found.lowerBound)
    }
    private func verified(in text: String, query: String) -> Range<String.Index>? {
      let raw = text as NSString
      guard range.location >= 0, NSMaxRange(range) <= raw.length,
        raw.range(of: query, options: .caseInsensitive, range: range, locale: .current) == range
      else { return nil }
      let start = String.Index(utf16Offset: range.location, in: text)
      return start..<String.Index(utf16Offset: NSMaxRange(range), in: text)
    }
    func excerpt(in text: String, query: String) -> Excerpt? {
      guard let literal = verified(in: text, query: query) else { return nil }
      // The three labels render independently. Keep a flag or a joined
      // emoji in one label without changing the search or reveal offsets.
      let found = text.rangeOfComposedCharacterSequences(for: literal)
      func flatten(_ part: Substring) -> String {
        String(part.map { $0.isWhitespace ? " " : $0 })
      }
      let before = text[..<found.lowerBound], after = text[found.upperBound...]
      let prefix = before.suffix(12), suffix = after.prefix(24)
      return Excerpt(before: (prefix.startIndex == text.startIndex ? "" : "…") + flatten(prefix),
        match: flatten(text[found].prefix(48)),
        after: flatten(suffix) + (suffix.endIndex == text.endIndex ? "" : "…"))
    }
  }
  static let limit = 10_000
  private(set) var hits = [Hit]()
  private var firstOmittedRow: Int?
  var clipped: Bool { firstOmittedRow != nil }
  private(set) var index = 0
  var selected: Hit? { hits.isEmpty ? nil : hits[index] }

  static func scan(_ query: String, count: Int, limit: Int = Self.limit,
    message: (Int) -> (id: String, text: String)?) throws -> Self {
    var result = Self()
    guard !query.isEmpty else { return result }
    let locale = Locale.current
    for row in 0..<count {
      try Task.checkCancellation()
      guard let (id, text) = message(row), !text.isEmpty else { continue }
      let raw = text as NSString
      var start = 0
      while start < raw.length {
        try Task.checkCancellation()
        let rest = NSRange(location: start, length: raw.length - start)
        let range = raw.range(of: query, options: .caseInsensitive, range: rest, locale: locale)
        guard range.location != NSNotFound, range.length > 0 else { break }
        guard result.hits.count < limit else { result.firstOmittedRow = row; return result }
        result.hits.append(Hit(id: id, row: row, range: range))
        start = NSMaxRange(range)
      }
    }
    return result
  }

  // The caller has a contiguous run of text appends to this final row.
  // Recheck the whole row because an append can complete a grapheme or
  // match. All hits in earlier messages keep their exact ranges.
  func rescanningLast(_ query: String, row: Int, id: String, text: String) throws -> Self {
    if let firstOmittedRow, firstOmittedRow < row { return self }
    var result = self
    result.index = 0
    while result.hits.last?.row == row { result.hits.removeLast() }
    let latest = try Self.scan(query, count: 1, limit: Self.limit - result.hits.count) { _ in (id, text) }
    result.hits.append(contentsOf: latest.hits.map { Hit(id: id, row: row, range: $0.range) })
    result.firstOmittedRow = latest.clipped ? row : nil
    return result
  }

  mutating func select(_ selection: Selection) {
    var first: Int?
    for i in hits.indices where hits[i].id.utf8.elementsEqual(selection.id.utf8) {
      if first == nil { first = i }
      if hits[i].range.location == selection.offset { index = i; return }
    }
    if let first { index = first }
  }

  // Paging can insert hundreds of rows before the current result.
  mutating func restore(_ previous: Hit?) {
    guard let previous else { return }
    if let found = hits.firstIndex(where: {
      $0.range == previous.range && $0.id.utf8.elementsEqual(previous.id.utf8)
    }) { index = found }
  }

  mutating func move(_ delta: Int) {
    guard !hits.isEmpty else { return }
    index = (index + delta % hits.count + hits.count) % hits.count
  }

  // A rendered paragraph can occur literally in a *different* source
  // paragraph. Only pair rows when each nonempty line produced one run.
  private static func paragraph(_ row: Int, source: String, runs: [String]) -> NSRange? {
    let lines = source.split(whereSeparator: \.isNewline)
    guard lines.count == runs.count,
      runs.allSatisfy({ !$0.isEmpty && !$0.contains(where: \.isNewline) }) else { return nil }
    let line = lines[row]
    return NSRange(line.startIndex..<line.endIndex, in: source)
  }

  static func sourceRange(_ selection: NSRange, row: Int, source: String, runs: [String]) -> NSRange? {
    guard source.utf8.count <= 131_072, runs.indices.contains(row),
      runs.reduce(0, { $0 + $1.utf8.count }) <= 131_072,
      selection.location >= 0, selection.length > 0,
      selection.location <= runs[row].utf16.count - selection.length else { return nil }
    let value = runs[row], raw = source as NSString
    if let line = paragraph(row, source: source, runs: runs) {
      return aligned(selection, in: value, source: raw, line: line)
    }
    // A heading, table or image can break the one-to-one correspondence.
    // Only use an entire run unique in both the source and the view tree.
    guard !runs.indices.contains(where: { $0 != row && runs[$0] == value }) else { return nil }
    let exact = raw.range(of: value, options: .literal)
    guard exact.location != NSNotFound,
      exact == raw.range(of: value, options: [.literal, .backwards]) else { return nil }
    return NSRange(location: exact.location + selection.location, length: selection.length)
  }

  private static func aligned(_ selection: NSRange, in value: String, source: NSString, line: NSRange) -> NSRange? {
    let exact = source.range(of: value, options: .literal, range: line)
    if exact.location != NSNotFound {
      guard exact == source.range(of: value, options: [.literal, .backwards], range: line) else { return nil }
      return NSRange(location: exact.location + selection.location, length: selection.length)
    }
    // Inline formatting removes delimiters. Find the earliest possible
    // first unit and latest possible last unit of the selection. Require
    // them to bound exactly the selected text, with no gaps or ambiguity.
    let body = Array(source.substring(with: line).utf16), shown = Array(value.utf16)
    let end = NSMaxRange(selection)
    var first = 0, last = body.count
    for unit in shown.prefix(selection.location + 1) {
      while first < last && body[first] != unit { first += 1 }
      guard first < last else { return nil }
      first += 1
    }
    first -= 1
    for unit in shown[(end - 1)...].reversed() {
      while last > first && body[last - 1] != unit { last -= 1 }
      guard last > first else { return nil }
      last -= 1
    }
    last += 1
    guard body[first..<last].elementsEqual(shown[selection.location..<end]) else { return nil }
    return NSRange(location: line.location + first, length: selection.length)
  }

  // Use the same occurrence in rendered text only if it is unambiguous.
  // Task checkboxes, link destinations and table rules can contain the
  // query without producing a corresponding TextKit range. A short piece
  // of adjacent literal text can distinguish the remaining visible hits.
  static func renderedHit(_ target: NSRange, query: String, source: String, runs: [String]) -> Hit? {
    // The exact-text and fenced code paths handle long runs directly.
    // Keep this extra work on the UI thread bounded to one Markdown piece.
    guard !runs.isEmpty, source.utf8.count <= 131_072,
      runs.reduce(0, { $0 + $1.utf8.count }) <= 131_072,
      let raw = try? scan(query, count: 1, limit: 512, message: { _ in ("", source) }), !raw.clipped,
      let index = raw.hits.firstIndex(where: { $0.range == target }),
      let shown = try? scan(query, count: runs.count, limit: 512, message: { ("", runs[$0]) }),
      !shown.clipped, !shown.hits.isEmpty else { return nil }
    if raw.hits.count == shown.hits.count {
      let candidate = shown.hits[index]
      if let line = paragraph(candidate.row, source: source, runs: runs) {
        guard NSIntersectionRange(target, line) == target else { return nil }
        let value = runs[candidate.row]
        // Link icons and typeset math insert attachments absent in the
        // source. Keep the paragraph check but don't try to align those.
        if !value.contains("\u{FFFC}"),
          aligned(candidate.range, in: value, source: source as NSString, line: line) != target { return nil }
      }
      return candidate
    }
    guard raw.hits.count > shown.hits.count else { return nil }
    let body = source as NSString
    let rendered = runs.map { $0 as NSString }
    for (left, right) in [(1, 0), (0, 1), (1, 1), (2, 0), (0, 2), (2, 2), (4, 0), (0, 4), (4, 4)] {
      guard target.location >= left, NSMaxRange(target) + right <= body.length,
        !UTF16.isTrailSurrogate(body.character(at: target.location - left)),
        !UTF16.isLeadSurrogate(body.character(at: NSMaxRange(target) + right - 1)) else { continue }
      let sample = body.substring(with: NSRange(location: target.location - left,
        length: left + target.length + right))
      func matches(_ range: NSRange, in text: NSString) -> Bool {
        guard range.location >= left, range.length == target.length,
          NSMaxRange(range) + right <= text.length else { return false }
        let local = NSRange(location: range.location - left, length: left + range.length + right)
        return text.compare(sample, options: .literal, range: local) == .orderedSame
      }
      let candidates = raw.hits.filter { matches($0.range, in: body) }
      let visible = shown.hits.indices.filter {
        let hit = shown.hits[$0]
        return matches(hit.range, in: rendered[hit.row])
      }
      if candidates.count == visible.count, let i = candidates.firstIndex(where: { $0.range == target }) {
        // Hidden markup can remove intervening hits, never reorder them.
        let j = visible[i]
        if j <= index && shown.hits.count - j <= raw.hits.count - index { return shown.hits[j] }
      }
    }
    return nil
  }
}

// thread/search returns an excerpt, not an item ID. Match the literal query
// first. Context disambiguates repeated hits but can never exclude one.
struct TranscriptLocator: Sendable {
  let query: String
  private let contexts: [NSRegularExpression]
  static func excerptTerm(_ query: String) -> String {
    query.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
  }
  // NSString matches canonical spellings, but ICU regex literals do not.
  // Expand only the small excerpt, never the transcript or its UTF-16 offsets.
  private static func pattern(_ word: Substring) -> String {
    let escape = NSRegularExpression.escapedPattern(for:)
    let text = String(word)
    guard !text.precomposedStringWithCanonicalMapping.utf8.elementsEqual(
      text.decomposedStringWithCanonicalMapping.utf8) else { return escape(text) }
    return text.map { character in
      let original = String(character)
      let composed = original.precomposedStringWithCanonicalMapping
      let decomposed = original.decomposedStringWithCanonicalMapping
      if composed.utf8.elementsEqual(decomposed.utf8) { return escape(original) }
      return "(?:" + escape(composed) + "|" + escape(decomposed) + ")"
    }.joined()
  }
  init(_ query: String, snippet: String = "") {
    self.query = query
    guard !snippet.isEmpty else { contexts = []; return }
    // Only the excerpt collapses whitespace. Keep literal punctuation at
    // either end of a query such as ".git" or "config.".
    let term = Self.excerptTerm(query)
    var trim = CharacterSet.whitespacesAndNewlines
    for mark in ["…", "."] where !term.hasPrefix(mark) && !term.hasSuffix(mark) {
      trim.insert(charactersIn: mark)
    }
    let body = String(snippet.prefix(224)).trimmingCharacters(in: trim)
    // A literal query can also contain the clipping mark added by Tandem
    // ("…") or the CLI ("... "). Try the intact excerpt first, then omit
    // at most one mark per edge, and only if the query is still present.
    var candidates = [body[...]]
    if body.hasPrefix("…") { candidates.append(body.dropFirst()) }
    else if body.hasPrefix("... ") { candidates.append(body.dropFirst(4)) }
    let end = body.hasSuffix("…") ? 1 : body.hasSuffix(" ...") ? 4 : 0
    if end > 0 { candidates += candidates.map { $0.dropLast(end) } }
    contexts = candidates.compactMap { excerpt in
      let candidate = excerpt.trimmingCharacters(in: .whitespacesAndNewlines)
      guard let match = candidate.range(of: term, options: .caseInsensitive, locale: .current),
        match != candidate.startIndex..<candidate.endIndex else { return nil }
      let parts = candidate.split(whereSeparator: { $0.isWhitespace })
      let pattern = parts.map(Self.pattern).joined(separator: "\\s+")
      return try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)
    }
  }

  func match(_ text: String) -> (range: NSRange, preferred: Bool)? {
    let source = text as NSString
    let all = NSRange(location: 0, length: source.length)
    let first = source.range(of: query, options: .caseInsensitive, range: all, locale: .current)
    guard first.location != NSNotFound else { return nil }
    // An earlier copy of the excerpt may differ in the query's own
    // indentation. Keep looking for one containing the literal term.
    for context in contexts {
      var specific: NSRange?
      context.enumerateMatches(in: text, range: all) { excerpt, _, stop in
        guard let excerpt else { return }
        let hit = source.range(of: query, options: .caseInsensitive, range: excerpt.range, locale: .current)
        if hit.location != NSNotFound { specific = hit; stop.pointee = true }
      }
      if let specific { return (specific, true) }
    }
    return (first, contexts.isEmpty)
  }
}

// Keep one extent (height + gap) per row. Prior pages grow to the left,
// live replies to the right. Each side is an appendable Fenwick tree, so
// neither a measured height nor replacing the pager shifts a long suffix.
struct TimelineOffsets {
  private struct Tree {
    // A node at i covers [i & (i + 1), i]. Adding the last node can reuse
    // all of its existing children, keeping a full build linear.
    var nodes = [CGFloat]()
    var count: Int { nodes.count }

    mutating func append(_ span: CGFloat) {
      var sum = span, i = count
      let start = i & (i + 1)
      while i > start {
        sum += nodes[i - 1]
        i &= i - 1
      }
      nodes.append(sum)
    }

    func prefix(_ end: Int) -> CGFloat {
      var i = end, sum: CGFloat = 0
      while i > 0 {
        sum += nodes[i - 1]
        i &= i - 1
      }
      return sum
    }

    mutating func set(_ index: Int, _ span: CGFloat) {
      let delta = span - (prefix(index + 1) - prefix(index))
      guard delta != 0 else { return }
      var i = index
      while i < nodes.count {
        nodes[i] += delta
        i |= i + 1
      }
    }

    // Descend by powers of two to locate the row in a single O(log n)
    // pass. At an exact boundary the row below it owns the point.
    func crossed(_ distance: CGFloat, reversed: Bool) -> Int {
      guard count > 0 else { return 0 }
      var bit = 1 << (Int.bitWidth - 1 - count.leadingZeroBitCount)
      var i = 0, remaining = distance
      while bit > 0 {
        let next = i + bit
        if next <= count {
          let span = nodes[next - 1]
          if reversed ? span < remaining : span <= remaining {
            remaining -= span
            i = next
          }
        }
        bit >>= 1
      }
      return i
    }
  }

  private let top: CGFloat = 62
  private var older = Tree()
  private var recent = Tree()
  var count: Int { older.count + recent.count }
  var indices: Range<Int> { 0..<count }
  private var pivot: CGFloat { top + older.prefix(older.count) }
  var end: CGFloat { pivot + recent.prefix(recent.count) }

  subscript(_ index: Int) -> CGFloat {
    let i = index - older.count
    return i < 0 ? pivot - older.prefix(-i) : pivot + recent.prefix(i)
  }

  func index(at y: CGFloat) -> Int {
    let d = y - pivot
    if d < 0 { return max(0, older.count - 1 - older.crossed(-d, reversed: true)) }
    return max(0, min(count - 1, older.count + recent.crossed(d, reversed: false)))
  }

  mutating func set(_ index: Int, span: CGFloat) {
    let i = index - older.count
    if i < 0 { older.set(-i - 1, span) }
    else { recent.set(i, span) }
  }

  mutating func replacePager(with spans: [CGFloat]) {
    guard let last = spans.last else { return }
    set(0, span: last)
    for span in spans.dropLast().reversed() { older.append(span) }
  }

  // A structural edit reaching into older pages invalidates the split.
  // Tell the caller where to start supplying replacement extents.
  mutating func discardSuffix(from start: Int) -> Int {
    if start < older.count {
      self = Self()
      return 0
    }
    recent.nodes.removeLast(count - start)
    return start
  }

  mutating func append(_ span: CGFloat) { recent.append(span) }
}
