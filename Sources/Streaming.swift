import Foundation

// Only the display clock may spread a burst over more than one refresh.
// Never let a continuous stream renew the budget for an older suffix.
struct ReplyBurst {
  private var deadline: ContinuousClock.Instant?
  private var remaining = 0

  func candidate(_ text: String) -> Bool {
    let bytes = text.utf8.count
    return bytes <= 8192 && bytes >= (deadline == nil ? 384 : 96)
  }

  mutating func cut(_ text: String, rate: Int, now: ContinuousClock.Instant = .now) -> String.Index? {
    guard rate >= 30, candidate(text) else { return nil }
    if let deadline, now >= deadline || remaining <= 1 { return nil }
    // New bytes may have joined a pending suffix since the previous frame.
    guard !text.utf8.contains(UInt8(ascii: "|")), !text.contains("```"), !text.contains("~~~") else { return nil }
    let count = text.count
    guard count >= 96 else { return nil }
    if deadline == nil {
      deadline = now.advanced(by: .milliseconds(45))
      remaining = min(4, 1 + rate / 30)
    }
    remaining = min(remaining, count / 48)
    let step = (count + remaining - 1) / remaining
    remaining -= 1
    // Partition at Character boundaries, including emoji sequences and CRLF.
    return text.index(text.startIndex, offsetBy: step)
  }
}

// An authoritative edit may preserve every grapheme while changing source
// bytes or UTF-16 offsets. Compare only valid UTF-8 from the two strings.
enum SourceText {
  // Preserve leading BOMs and embedded NULs. On macOS 14, reject repaired UTF-8
  // by comparing the decoded bytes to the input.
  static func validUTF8<Bytes: Collection>(_ bytes: Bytes) -> String? where Bytes.Element == UInt8 {
    if #available(macOS 15, iOS 18, *) {
      return String(validating: bytes, as: UTF8.self)
    }
    let text = String(decoding: bytes, as: UTF8.self)
    return text.utf8.elementsEqual(bytes) ? text : nil
  }

  static func identical(_ lhs: String, _ rhs: String) -> Bool {
    lhs.utf8.count == rhs.utf8.count && starts(lhs, with: rhs)
  }

  // A nonterminal item can end mid-grapheme. Keep the already received
  // suffix for both byte prefixes and canonical replays of earlier text.
  static func replaysPrefix(_ prefix: String, of text: String) -> Bool {
    starts(text, with: prefix) || text.hasPrefix(prefix)
  }

  static func starts(_ text: String, with prefix: String) -> Bool {
    let count = prefix.utf8.count
    guard count > 0 else { return true }
    guard count <= text.utf8.count else { return false }
    var incoming = text, previous = prefix
    return incoming.withUTF8 { current in
      previous.withUTF8 { old in
        guard let a = current.baseAddress, let b = old.baseAddress else { return false }
        return a == b || memcmp(a, b, count) == 0
      }
    }
  }
}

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
// complete lines open or close code. A Markdown example may use either
// marker to quote an entire block delimited by the other one.
struct ReplyFence {
  private var width = 0
  private var marker: UInt8 = 0
  var open: Bool { width != 0 }

  static func isMarker(_ byte: UInt8) -> Bool {
    byte == UInt8(ascii: "`") || byte == UInt8(ascii: "~")
  }

  mutating func consume(_ line: Substring) -> Range<String.Index>? {
    let bytes = line.utf8
    guard let start = bytes.prefix(4).firstIndex(where: { $0 != 32 }) else { return nil }
    let byte = bytes[start]
    guard open ? byte == marker : Self.isMarker(byte) else { return nil }
    let suffix = bytes[start...].drop(while: { $0 == byte })
    let count = bytes.distance(from: start, to: suffix.startIndex)
    guard count >= max(width, 3) else { return nil }
    if open {
      guard suffix.allSatisfy({ $0 == 32 || $0 == 9 }) else { return nil }
      width = 0
      return line.startIndex..<line.endIndex
    }
    // Only a backtick opener forbids backticks in the info string.
    guard byte != UInt8(ascii: "`") || !suffix.contains(byte) else { return nil }
    marker = byte
    width = count
    return line.startIndex..<suffix.startIndex
  }

  static func sections(_ text: String) -> [String] {
    let bytes = text.utf8
    var source = text
    return source.withUTF8 { buffer in
      // Plain long replies rarely contain either marker.
      if buffer.count > 480, let base = buffer.baseAddress,
        memchr(base, 0x60, buffer.count) == nil, memchr(base, 0x7E, buffer.count) == nil
      { return [text] }

      func startsLine(_ index: Int) -> Bool {
        if index == 0 { return true }
        switch buffer[index - 1] {
        case 10...13: return true
        case 0x85: return index >= 2 && buffer[index - 2] == 0xC2
        case 0xA8, 0xA9: return index >= 3 && buffer[index - 2] == 0x80 && buffer[index - 3] == 0xE2
        default: return false
        }
      }

      var parts = [String]()
      var fence = Self()
      var start = 0
      var cursor = 0
      // Stay in one UTF-8 buffer while rejecting inline runs and the other
      // fence marker inside code. Resolve String indices for line candidates only.
      while cursor + 2 < buffer.count {
        let byte = buffer[cursor + 2]
        if !Self.isMarker(byte) || (fence.open && byte != fence.marker) { cursor += 3; continue }
        if buffer[cursor + 1] != byte { cursor += 2; continue }
        if buffer[cursor] != byte { cursor += 1; continue }

        var left = cursor
        cursor += 3
        for _ in 0..<3 {
          guard left > 0, buffer[left - 1] == 32 else { break }
          left -= 1
        }
        guard startsLine(left) else { continue }
        let line = bytes.index(bytes.startIndex, offsetBy: left)
        let end = text[line...].firstIndex(where: \.isNewline) ?? text.endIndex
        cursor = bytes.distance(from: bytes.startIndex, to: end)
        guard let range = fence.consume(text[line..<end]) else { continue }
        let lower = bytes.distance(from: bytes.startIndex, to: range.lowerBound)
        parts.append(String(decoding: buffer[start..<lower], as: UTF8.self))
        start = bytes.distance(from: bytes.startIndex, to: range.upperBound)
      }
      if parts.isEmpty { return [text] }
      parts.append(String(decoding: buffer[start...], as: UTF8.self))
      return parts
    }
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
  private var displayBytes = 0
  private var displayLine = 0
  private var last = ""
  private(set) var pieces = [String]()

  // Before the length threshold, a reply can receive dozens of small
  // appends. Check the pipe and both kinds of fence in a single pass.
  private static func hasBlockMarker(_ text: String) -> Bool {
    var source = text
    return source.withUTF8 { buffer in
      for i in buffer.indices {
        let byte = buffer[i]
        if byte == UInt8(ascii: "|") { return true }
        if ReplyFence.isMarker(byte), i >= 2, buffer[i - 1] == byte, buffer[i - 2] == byte { return true }
      }
      return false
    }
  }

  private static func possibleDisplay(_ line: Substring) -> Bool {
    guard line.utf8.count <= 4096 else { return false }
    let rest = line.utf8.drop(while: { $0 == 32 })
    guard let first = rest.first else { return false }
    if first == 36 || first == 92 { return true }
    // Formula.block allows mixed whitespace after an initial ASCII space.
    // ReplyMarkdown splits on LF (including CRLF), whereas the streaming
    // scanner also visits soft breaks that cannot start a Markdown block.
    switch first {
    case 9: break
    case 0xC2, 0xE1, 0xE2, 0xE3:  // Possible UTF-8 prefixes for Foundation whitespace.
      guard CharacterSet.whitespaces.contains(line.unicodeScalars[rest.startIndex]) else { return false }
    default: return false
    }
    let source = line.base.utf8
    return line.startIndex == source.startIndex || source[source.index(before: line.startIndex)] == 10
  }

  mutating func render(_ text: String) -> [String] {
    if !SourceText.starts(text, with: last) {
      self = Self()
    } else if last.utf8.count == text.utf8.count && !pieces.isEmpty {
      return pieces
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
    if searched > 0 || bytes.count > 480 || Self.hasBlockMarker(text) {
      var begin = bytes.index(bytes.startIndex, offsetBy: consumed)
      var cursor = bytes.index(bytes.startIndex, offsetBy: searched)
      searched = bytes.count
      // UTF-8 lead bytes for LF...CR, NEL, line and paragraph separators.
      func nextBreak(from index: String.Index) -> String.Index? {
        func possible(_ b: UInt8) -> Bool { (10...13).contains(b) || b == 0xC2 || b == 0xE2 }
        if let offset = bytes.withContiguousStorageIfAvailable({ buffer -> Int in
          let i = bytes.distance(from: bytes.startIndex, to: index)
          return buffer[i...].firstIndex(where: possible) ?? buffer.count
        }) {
          return offset == bytes.count ? nil : bytes.index(bytes.startIndex, offsetBy: offset)
        }
        return bytes[index...].firstIndex(where: possible)
      }
      while let newline = nextBreak(from: cursor) {
        // Check complete UTF-8 from String. Common symbols such as © and →
        // share a lead byte with NEL and LS/PS, but never end a line.
        if bytes[newline] >= 0x80 {
          let second = bytes.index(after: newline)
          if bytes[newline] == 0xC2 {
            if bytes[second] != 0x85 { cursor = bytes.index(after: second); continue }
          } else {
            let third = bytes.index(after: second)
            if bytes[second] != 0x80 || !(0xA8...0xA9).contains(bytes[third]) {
              cursor = bytes.index(after: third)
              continue
            }
          }
        }
        // LF is one byte. Advance other candidates as Characters for CRLF.
        // Revisit a terminal newline in case a lone CR gains its LF.
        let end = bytes[newline] == 10 ? bytes.index(after: newline) : text.index(after: newline)
        guard end < text.endIndex else {
          searched = bytes.distance(from: bytes.startIndex, to: newline)
          break
        }
        let start = bytes.index(bytes.startIndex, offsetBy: lineStart)
        lineStart = bytes.distance(from: bytes.startIndex, to: end)
        cursor = end
        lines += 1
        // A nonempty ordinary line cannot split a paragraph or change a
        // fence. A pending display equation can close at the end of any line.
        if start != newline, displayEnd == nil {
          switch bytes[start] {
          case UInt8(ascii: " "):
            // A closing fence may be indented by up to three spaces.
            if fence.open && !bytes[start..<newline].prefix(4).contains(where: ReplyFence.isMarker) { continue }
          case UInt8(ascii: "$"), UInt8(ascii: "\\"), UInt8(ascii: "`"), UInt8(ascii: "~"): break
          default: continue
          }
        }
        let line = text[start..<newline]
        let before = fence.open
        _ = fence.consume(line)
        // A blank line inside a display equation must not freeze half of
        // it. Bound an unfinished opener just like Formula.block, and keep
        // code fences on the fast path even when they contain dollar signs.
        if before || fence.open {
          displayEnd = nil
        } else if let closing = displayEnd {
          // ReplyMarkdown normalizes CRLF before Formula.block counts a
          // single separator per line. Only the opening line is trimmed.
          displayBytes += line.utf8.count + 1
          // Only trim candidate closers. Ordinary lines still count in full.
          let marker = closing == "$$" ? UInt8(ascii: "$") : UInt8(ascii: "]")
          if displayBytes > 4096 || lines - displayLine > 65
            || (line.utf8.contains(marker) && line.trimmingCharacters(in: .whitespaces).hasSuffix(closing))
          { displayEnd = nil }
        } else if Self.possibleDisplay(line) {
          let trimmed = line.trimmingCharacters(in: .whitespaces)
          let closing = trimmed.hasPrefix("$$") ? "$$" : (trimmed.hasPrefix("\\[") ? "\\]" : nil)
          if let closing, trimmed.utf8.count == 2 || !trimmed.hasSuffix(closing) {
            displayEnd = closing
            displayBytes = trimmed.utf8.count
            displayLine = lines
          }
        }
        // Give a table and a following code sample separate layout turns.
        // A later combining mark can change a Character, but not its first byte.
        let nextBlock = line.isEmpty && lines >= 2
          && (bytes[end] == UInt8(ascii: "|") || ReplyFence.isMarker(bytes[end]))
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
