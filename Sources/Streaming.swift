import Foundation

// A platform-independent invalidation cursor. A consumer may skip any number
// of flushes, but must never patch across a history or structure change.
struct TextAppendRange: Sendable {
  private var base = 0
  private var item: String?

  mutating func record(revision: Int, appending id: String?) {
    if id == nil { base = revision }
    else if item != id { base = revision - 1 }
    item = id
  }

  func accepts(_ id: String, since stamp: Int) -> Bool {
    item == id && stamp >= base
  }
}

// Both the streaming splitter and Markdown renderer need to agree on which
// complete lines open or close code. A shorter run within a longer fence, or
// literal backticks in a string, must not turn the rest of the code into prose.
struct ReplyFence {
  private var width = 0
  var open: Bool { width != 0 }

  mutating func consume(_ line: Substring) -> Range<String.Index>? {
    let bytes = line.utf8
    let tick = UInt8(ascii: "`")
    guard let marker = bytes.prefix(4).firstIndex(where: { $0 != 32 }), bytes[marker] == tick else {
      return nil
    }
    let suffix = bytes[marker...].drop(while: { $0 == tick })
    let count = bytes.distance(from: marker, to: suffix.startIndex)
    guard count >= max(width, 3) else { return nil }
    if open {
      guard suffix.allSatisfy({ $0 == 32 || $0 == 9 }) else { return nil }
      width = 0
      return line.startIndex..<line.endIndex
    }
    guard !suffix.contains(tick) else { return nil }
    width = count
    return line.startIndex..<suffix.startIndex
  }

  static func sections(_ text: String) -> [String] {
    let bytes = text.utf8
    let tick = UInt8(ascii: "`")
    var start = bytes.startIndex
    var cursor = start
    var parts = [String]()
    var fence = Self()
    // Scan for candidate markers in UTF-8. Avoid splitting a large live
    // document into a new array of lines on every update.
    func candidate(from index: String.Index) -> String.Index? {
      // Most ticks in JavaScript templates and Markdown examples are single.
      // A non-tick at the end of a three-byte window rules out all three starts.
      if let offset = bytes.withContiguousStorageIfAvailable({ buffer -> Int in
        var i = bytes.distance(from: bytes.startIndex, to: index)
        while i + 2 < buffer.count {
          if buffer[i + 2] != tick { i += 3 }
          else if buffer[i + 1] != tick { i += 2 }
          else if buffer[i] != tick { i += 1 }
          else { return i }
        }
        return buffer.count
      }) {
        return offset == bytes.count ? nil : bytes.index(bytes.startIndex, offsetBy: offset)
      }
      return bytes[index...].firstRange(of: "```".utf8)?.lowerBound
    }
    while let next = candidate(from: cursor) {
      cursor = bytes.index(next, offsetBy: 3)
      var left = next
      for _ in 0..<3 where left != bytes.startIndex {
        let prior = bytes.index(before: left)
        guard bytes[prior] == 32 else { break }
        left = prior
      }
      // An ASCII tick can share a grapheme with a preceding Unicode scalar.
      // Check the actual scalar immediately before the candidate indentation.
      let scalars = text.unicodeScalars
      guard left == text.startIndex || Character(scalars[scalars.index(before: left)]).isNewline else {
        continue
      }
      cursor = text[left...].firstIndex(where: \.isNewline) ?? text.endIndex
      guard let range = fence.consume(text[left..<cursor]) else { continue }
      parts.append(String(decoding: bytes[start..<range.lowerBound], as: UTF8.self))
      start = range.upperBound
    }
    if parts.isEmpty { return [text] }
    parts.append(String(decoding: bytes[start...], as: UTF8.self))
    return parts
  }
}

// Split only between paragraphs outside fenced code. Keep tables and open
// fences intact. A live reply reparses its final slice as it grows.
struct ReplySlices: Sendable {
  private var consumed = 0
  // Byte offsets survive appends, including those extending a grapheme.
  // A line is parsed only once, after its terminator becomes stable.
  private var lineStart = 0
  private var searched = 0
  private var fence = ReplyFence()
  private var lines = 0
  private var displayEnd: String?
  private var displayStart = 0
  private var displayLine = 0
  private var last = ""
  private(set) var pieces = [String]()
  mutating func render(_ text: String) -> [String] {
    if last.utf8.elementsEqual(text.utf8) && !pieces.isEmpty { return pieces }
    if !text.utf8.starts(with: last.utf8) {
      self = Self()
    }
    appendVerified(text)
    return pieces
  }

  // Call only for a verified append to the same item. Frozen blocks stay
  // in place, including when one batch closes several paragraphs.
  mutating func appendVerified(_ text: String) {
    if !pieces.isEmpty { pieces.removeLast() }
    let bytes = text.utf8
    // Once enabled, keep scanning even when the mutable slice is short.
    // Otherwise streaming and loading the same history can split differently.
    if searched > 0 || bytes.count > 480 || bytes.contains(UInt8(ascii: "|"))
      || (bytes.contains(UInt8(ascii: "`")) && bytes.firstRange(of: "```".utf8) != nil)
    {
      var begin = bytes.index(bytes.startIndex, offsetBy: consumed)
      var cursor = bytes.index(bytes.startIndex, offsetBy: searched)
      searched = bytes.count
      // UTF-8 lead bytes for LF...CR, NEL, line and paragraph separators.
      // Only decode non-ASCII candidates that might actually be a break.
      while let newline = bytes[cursor...].firstIndex(where: {
        (10...13).contains($0) || $0 == 0xC2 || $0 == 0xE2
      }) {
        if bytes[newline] >= 0x80 && !Character(text.unicodeScalars[newline]).isNewline {
          cursor = text.unicodeScalars.index(after: newline)
          continue
        }
        // Advance as a Character so CRLF is one break. Revisit a terminal
        // newline on the next append: a lone CR might still gain its LF.
        let end = text.index(after: newline)
        guard end < text.endIndex else {
          searched = bytes.distance(from: bytes.startIndex, to: newline)
          break
        }
        let line = text[bytes.index(bytes.startIndex, offsetBy: lineStart)..<newline]
        lineStart = bytes.distance(from: bytes.startIndex, to: end)
        cursor = end
        let before = fence.open
        _ = fence.consume(line)
        lines += 1
        // A blank line inside a display equation must not freeze half of
        // it. Bound an unfinished opener just like Formula.block, and keep
        // code fences on the fast path even when they contain dollar signs.
        if before || fence.open {
          displayEnd = nil
        } else if let closing = displayEnd {
          if lineStart - displayStart > 4096 || lines - displayLine > 65
            || line.trimmingCharacters(in: .whitespaces).hasSuffix(closing)
          { displayEnd = nil }
        } else if line.utf8.count <= 4096,
          let first = line.utf8.drop(while: { $0 == 32 }).first, first == 36 || first == 92
        {
          let trimmed = line.trimmingCharacters(in: .whitespaces)
          let closing = trimmed.hasPrefix("$$") ? "$$" : (trimmed.hasPrefix("\\[") ? "\\]" : nil)
          if let closing, trimmed.utf8.count == 2 || !trimmed.hasSuffix(closing) {
            displayEnd = closing
            displayStart = lineStart - line.utf8.count
            displayLine = lines
          }
        }
        // Give a table and a following code sample separate layout turns.
        // A later combining mark can change a Character, but not its first byte.
        let nextBlock = line.isEmpty && lines >= 2
          && (bytes[end] == UInt8(ascii: "|") || bytes[end] == UInt8(ascii: "`"))
        let paragraph = (before || line.isEmpty) && lines >= 6
        if !fence.open && displayEnd == nil && (nextBlock || paragraph || (before && lineStart - consumed > 480)) {
          let part = String(text[begin..<end])
          pieces.append(part)
          consumed = lineStart
          begin = end
          lines = 0
        }
      }
    }
    last = text
    pieces.append(consumed == 0 ? text : String(text[bytes.index(bytes.startIndex, offsetBy: consumed)...]))
  }
}
