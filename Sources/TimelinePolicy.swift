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

  enum ScrollAction { case move, pullEarlier, bounce }

  // AppKit reports every step of an elastic overscroll as a bounds change.
  // A short preview can bounce at either end before its bookmark is loaded.
  static func scrollAction(from previous: CGFloat, to y: CGFloat, maximum: CGFloat,
    canResumeFollowing: Bool) -> ScrollAction {
    if readingTop(previous, maximum: maximum) != readingTop(y, maximum: maximum) { return .move }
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
      && !bytes.contains(UInt8(ascii: "`"))
  }
}

// thread/search returns an excerpt, not an item ID. Match the literal query
// first. Context disambiguates repeated hits but can never exclude one.
struct TranscriptLocator: Sendable {
  let query: String
  private let context: NSRegularExpression?
  init(_ query: String, snippet: String = "") {
    self.query = query
    let body = String(snippet.prefix(224)).trimmingCharacters(in: CharacterSet(charactersIn: "…. ")
      .union(.whitespacesAndNewlines))
    // The sidebar collapses whitespace. Escape all user and message text.
    if body.utf8.count > query.utf8.count && body.localizedCaseInsensitiveContains(query) {
      let parts = body.split(whereSeparator: { $0.isWhitespace })
      let pattern = parts.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: "\\s+")
      context = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)
    } else { context = nil }
  }

  func match(_ text: String) -> (range: NSRange, preferred: Bool)? {
    let source = text as NSString
    let all = NSRange(location: 0, length: source.length)
    let first = source.range(of: query, options: .caseInsensitive, range: all, locale: .current)
    guard first.location != NSNotFound else { return nil }
    guard let context else { return (first, true) }
    if let excerpt = context.firstMatch(in: text, range: all) {
      let specific = source.range(of: query, options: .caseInsensitive, range: excerpt.range, locale: .current)
      if specific.location != NSNotFound { return (specific, true) }
    }
    return (first, false)
  }
}
