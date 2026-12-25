// Pure Swift: both scroll adapters can use the same policy, in points.
// A partially visible Markdown block can reflow above the insertion point;
// freeze only when the entire mutable block is below the viewport.
enum StreamViewport {
  static func shouldDefer(distanceBelow: Double, following: Bool, deferred: Bool) -> Bool {
    !following && distanceBelow > (deferred ? 160 : 80)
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
