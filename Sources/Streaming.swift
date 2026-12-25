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
  private var last = ""
  private(set) var pieces = [String]()
  mutating func render(_ text: String) -> [String] {
    if last.utf8.elementsEqual(text.utf8) && !pieces.isEmpty { return pieces }
    if !text.utf8.starts(with: last.utf8) {
      pieces = []
      consumed = 0
    }
    appendVerified(text)
    return pieces
  }

  // Call only for a verified append to the same item. Frozen blocks stay
  // in place, including when one batch closes several paragraphs.
  mutating func appendVerified(_ text: String) {
    if !pieces.isEmpty { pieces.removeLast() }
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
          pieces.append(part)
          consumed += part.utf8.count
          begin = end
          lines = 0
        }
      }
    }
    last = text
    pieces.append(String(text[text.utf8.index(text.utf8.startIndex, offsetBy: consumed)...]))
  }
}
