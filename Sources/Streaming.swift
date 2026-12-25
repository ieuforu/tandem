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
  // Scan only complete lines and resume at a stable UTF-8 line boundary.
  // Keep the unfinished line mutable, even inside a very long code fence.
  private var scanned = 0
  private var fenced = false
  private var lines = 0
  private var last = ""
  private(set) var pieces = [String]()
  mutating func render(_ text: String) -> [String] {
    if last.utf8.elementsEqual(text.utf8) && !pieces.isEmpty { return pieces }
    if !text.utf8.starts(with: last.utf8) {
      pieces = []
      consumed = 0
      scanned = 0
      fenced = false
      lines = 0
    }
    appendVerified(text)
    return pieces
  }

  // Call only for a verified append to the same item. Frozen blocks stay
  // in place, including when one batch closes several paragraphs.
  mutating func appendVerified(_ text: String) {
    if !pieces.isEmpty { pieces.removeLast() }
    let start = text.utf8.index(text.utf8.startIndex, offsetBy: consumed)
    // A short reply can still contain a table, fenced code and prose.
    if text.utf8.count - consumed > 480 || text[start...].contains("```")
      || text[start...].contains("|")
    {
      var begin = start
      let scanStart = text.utf8.index(text.utf8.startIndex, offsetBy: scanned)
      for line in text[scanStart...].split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
        guard line.endIndex < text.endIndex else { break }
        let end = text.index(after: line.endIndex)
        // A boundary is only committed once a following character exists.
        guard end < text.endIndex else { break }
        scanned += text[line.startIndex..<end].utf8.count
        let before = fenced
        if line.contains("```") && line.components(separatedBy: "```").count % 2 == 0 {
          fenced.toggle()
        }
        lines += 1
        // Give a table and a following code sample separate layout turns.
        // Only inspect the first character after a blank line. Later characters
        // may not have arrived yet when streaming one token at a time.
        let nextBlock = line.isEmpty && lines >= 2 && (text[end] == "|" || text[end] == "`")
        let paragraph = (before || line.isEmpty) && lines >= 6
        if !fenced && (nextBlock || paragraph || (before && scanned - consumed > 480)) {
          let part = String(text[begin..<end])
          pieces.append(part)
          consumed = scanned
          begin = end
          lines = 0
        }
      }
    }
    last = text
    pieces.append(String(text[text.utf8.index(text.utf8.startIndex, offsetBy: consumed)...]))
  }
}
