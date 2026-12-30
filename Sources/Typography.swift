import Combine
import SwiftUI

// A value snapshot can be passed to off-main paragraph preparation without
// reading defaults, observing SwiftUI state, or changing style mid-paragraph.
struct ReadingStyle: Hashable, Codable, Sendable {
  enum Body: String, Codable, CaseIterable {
    case system = "系统默认", pingFang = "苹方", song = "宋体"
  }
  enum Code: String, Codable, CaseIterable {
    case system = "系统等宽", menlo = "Menlo", monaco = "Monaco"
  }
  enum Density: String, Codable, CaseIterable {
    case compact = "紧凑", standard = "标准", relaxed = "宽松"
    var gapFactor: CGFloat {
      switch self {
      case .compact: 0.24
      case .standard: 0.40
      case .relaxed: 0.56
      }
    }
  }
  enum Tracking: String, Codable, CaseIterable {
    case tight = "紧凑", automatic = "自动", loose = "舒展"
  }
  enum Width: String, Codable, CaseIterable {
    case narrow = "窄", standard = "适中", wide = "宽"
  }
  var body: Body = .system
  var code: Code = .system
  var bodySize = 15
  var codeSize = 13
  var density: Density = .standard
  var width: Width = .standard
  // Existing v1 preferences omit the override. Resetting it should produce
  // the exact same style (and cache key) as a fresh installation.
  private(set) var trackingOverride: Tracking?
  var tracking: Tracking {
    get { trackingOverride ?? .automatic }
    set { trackingOverride = newValue == .automatic ? nil : newValue }
  }
  static let bodyRange = 12...22
  static let codeRange = 10...20

  var size: CGFloat { CGFloat(bodySize) }
  var column: CGFloat {
    switch width {
    case .narrow: min(size * 36, 720)
    case .standard: min((size * 736 / 15).rounded(), 960)
    case .wide: min(size * 56, 1120)
    }
  }
  var lineGap: CGFloat { lineGap(for: nil) }
  func lineGap(for available: CGFloat?) -> CGFloat {
    // Adjust for the actual reading width.
    // Quantize to whole points so a live resize can reuse paragraph layouts.
    let count = min(column, available ?? column) / size
    let correction = min(12, max(-12, count - 46)) / 100
    return max(2, (size * (density.gapFactor + correction)).rounded())
  }
  var codeGap: CGFloat { max(2, (CGFloat(codeSize) * density.gapFactor).rounded()) }
  // Timeline estimates need the same inter-block gap before the viewport
  // is measured. Only the lines inside a block respond to live resizing.
  var blockGap: CGFloat { lineGap + 3 }
  // Use the same density in wrapping TextKit blocks and fixed-pitch rows.
  var tablePadding: CGFloat {
    switch density {
    case .compact: 8
    case .standard: 11
    case .relaxed: 14
    }
  }
  var tableLineHeight: CGFloat { max(18, ceil(size * 1.2)) }
  var toolSize: CGFloat { max(12, size - 2) }

  func letterSpacing(heading: CGFloat? = nil) -> CGFloat {
    if let points = heading {
      return points * (points >= size + 5 ? -0.022 : -0.012)
    }
    switch tracking {
    case .tight: return -size * 0.018
    case .automatic: return max(0, 15 - size) * 0.07
    case .loose: return size * 0.045
    }
  }

  func font(_ weight: NSFont.Weight = .regular, at points: CGFloat? = nil) -> NSFont {
    let points = points ?? size
    let bold = weight != .regular
    let name: String
    switch body {
    case .system: return .systemFont(ofSize: points, weight: weight)
    case .pingFang: name = bold ? "PingFangSC-Semibold" : "PingFangSC-Regular"
    case .song: name = bold ? "STSongti-SC-Bold" : "STSongti-SC-Regular"
    }
    return NSFont(name: name, size: points) ?? .systemFont(ofSize: points, weight: weight)
  }

  func mono(_ weight: NSFont.Weight = .regular, inline: Bool = false) -> NSFont {
    let points = inline ? min(size, CGFloat(codeSize)) : CGFloat(codeSize)
    if code != .system, let face = NSFont(name: code.rawValue, size: points) {
      if weight != .regular, let bold = NSFont(name: code.rawValue + "-Bold", size: points) { return bold }
      return face
    }
    return .monospacedSystemFont(ofSize: points, weight: weight)
  }
}

// Keep the original Unicode, including explicit spaces. Only the trailing
// advance of a glyph changes. Lookahead lets both edges of "第3次" match.
// A keycap or variation selector following a digit belongs to the emoji.
enum MixedScriptSpacing {
  static let literal = NSAttributedString.Key("Tandem.inlineCode")
  private static let edges = try! NSRegularExpression(
    pattern: #"\p{sc=Han}(?=[\p{sc=Latin}0-9](?![\uFE0F\u20E3]))|[\p{sc=Latin}0-9][\p{Mn}&&[^\uFE0F]]*+(?=\p{sc=Han})"#)

  static func boundaries(_ text: String, apply: (NSRange) -> Void) {
    let count = text.utf16.count
    guard text.utf8.count != count else { return }
    withoutActuallyEscaping(apply) { visit in
      edges.enumerateMatches(in: text, range: NSRange(location: 0, length: count)) { match, _, _ in
        if let match { visit(match.range) }
      }
    }
  }

  // Apply after Markdown parsing, so links and emphasis never mask a
  // boundary. Inline code is literal internally, but can have outer space.
  static func apply(to text: NSMutableAttributedString, from offset: Int = 0) {
    guard text.length > 1 else { return }
    let contents = text.mutableString
    let start = offset == 0 ? 0 : contents.rangeOfComposedCharacterSequence(at: offset - 1).location
    let tail = contents.substring(from: start)
    boundaries(tail) { edge in
      let left = start + edge.location
      let right = left + edge.length
      if text.attribute(literal, at: left, effectiveRange: nil) != nil,
        text.attribute(literal, at: right, effectiveRange: nil) != nil { return }
      guard let font = text.attribute(.font, at: left, effectiveRange: nil) as? NSFont else { return }
      text.addAttribute(.tracking, value: font.pointSize / 8,
        range: NSRange(location: left, length: edge.length))
    }
  }
}

extension ReadingStyle {
  // SwiftUI draws short streaming tails and the preview.
  // Keep its tracking in sync with the selectable TextKit document.
  func spaced(_ source: AttributedString, heading: CGFloat? = nil) -> AttributedString {
    let base = letterSpacing(heading: heading)
    var result = source
    if base != 0 {
      for run in source.runs where run.inlinePresentationIntent?.contains(.code) != true {
        result[run.range].tracking = base
      }
    }
    MixedScriptSpacing.boundaries(String(source.characters)) { edge in
      guard let range = Range<AttributedString.Index>(edge, in: result) else { return }
      var points = heading ?? size
      if result[range].inlinePresentationIntent?.contains(.code) == true {
        if result[range.upperBound...].runs.first?.inlinePresentationIntent?.contains(.code) == true { return }
        points = min(size, CGFloat(codeSize))
      }
      result[range].tracking = points / 8
    }
    return result
  }
}

@MainActor final class ReadingPreferences: ObservableObject {
  static let shared = ReadingPreferences()
  static let key = "Tandem.readingStyle.v1"
  // The live host and the UI dylib may own distinct Swift types.
  static let changed = Notification.Name("Tandem.readingStyleChanged")
  private let defaults: UserDefaults
  private var observation: AnyCancellable?
  @Published private(set) var style: ReadingStyle

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    style = Self.read(defaults)
    observation = NotificationCenter.default.publisher(for: Self.changed, object: defaults)
      .sink { [weak self] _ in
        guard let self else { return }
        let next = Self.read(self.defaults)
        if self.style != next { self.style = next }
      }
  }
  private static func read(_ defaults: UserDefaults) -> ReadingStyle {
    guard let data = defaults.data(forKey: key),
      let value = try? JSONDecoder().decode(ReadingStyle.self, from: data),
      ReadingStyle.bodyRange.contains(value.bodySize), ReadingStyle.codeRange.contains(value.codeSize)
    else { return ReadingStyle() }
    return value
  }
  func set(_ next: ReadingStyle) {
    guard style != next, ReadingStyle.bodyRange.contains(next.bodySize),
      ReadingStyle.codeRange.contains(next.codeSize),
      let data = try? JSONEncoder().encode(next) else { return }
    defaults.set(data, forKey: Self.key)
    style = next
    NotificationCenter.default.post(name: Self.changed, object: defaults)
  }
  func zoom(_ delta: Int) {
    var value = style
    if delta == 0 {
      value.bodySize = ReadingStyle().bodySize
      value.codeSize = ReadingStyle().codeSize
    } else {
      guard ReadingStyle.bodyRange.contains(value.bodySize + delta) else { return }
      value.bodySize += delta
      let range = ReadingStyle.codeRange
      value.codeSize = min(range.upperBound, max(range.lowerBound, value.codeSize + delta))
    }
    set(value)
  }
}
