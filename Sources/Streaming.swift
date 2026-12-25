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

// Split only between paragraphs outside fenced code. Keep tables and open
// fences intact. A live reply reparses its final slice as it grows.
struct ReplySlices: Sendable {
  private var consumed = 0
  // Byte offsets survive appends, including those extending a grapheme.
  // A line is parsed only once, after its terminator becomes stable.
  private var lineStart = 0
  private var searched = 0
  private var fenced = false
  private var lines = 0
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
        let before = fenced
        if line.contains("```") && line.components(separatedBy: "```").count % 2 == 0 {
          fenced.toggle()
        }
        lines += 1
        // Give a table and a following code sample separate layout turns.
        // A later combining mark can change a Character, but not its first byte.
        let nextBlock = line.isEmpty && lines >= 2
          && (bytes[end] == UInt8(ascii: "|") || bytes[end] == UInt8(ascii: "`"))
        let paragraph = (before || line.isEmpty) && lines >= 6
        if !fenced && (nextBlock || paragraph || (before && lineStart - consumed > 480)) {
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
