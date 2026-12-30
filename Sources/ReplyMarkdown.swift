import Foundation
#if LIVE && !LEGACY_STREAM && !LEGACY_FENCE_BOUNDARY
  @testable import TandemCore
#endif

// Parsing is independent of AppKit. Only immutable values cross the task
// boundary. Fonts, text views, attachments and measurement remain on MainActor.
enum ReplyMarkdown {
  static func sections(_ text: String) -> [String] {
    #if LEGACY_FENCE_BOUNDARY
      return text.components(separatedBy: "```")
    #else
      return ReplyFence.sections(text)
    #endif
  }

  struct ListItem: Sendable {
    var marker: String
    var text: String
    var inset: CGFloat
    var task: Bool?
    init?(_ raw: String) {
      let leading = raw.prefix { $0 == " " || $0 == "\t" }
      let line = raw[leading.endIndex...]
      guard let first = line.first, first == "*" || first == "+" || first == "-" || first.isNumber
      else { return nil }
      // The longest accepted marker has ten characters including punctuation.
      guard let split = line.prefix(11).firstIndex(where: { $0 == " " || $0 == "\t" }) else { return nil }
      let tag = line[..<split]
      var value = line[split...].drop(while: { $0 == " " || $0 == "\t" })
      if ["*", "+", "-"].contains(String(tag)) {
        marker = "•"
        if value.hasPrefix("[ ] ") || value.prefix(4).lowercased() == "[x] " {
          task = !value.hasPrefix("[ ] ")
          value = value.dropFirst(4)
        }
      } else if tag.count > 1 && tag.count < 11 && (tag.last == "." || tag.last == ")")
        && tag.dropLast().allSatisfy(\.isNumber)
      {
        marker = String(tag)
      } else {
        return nil
      }
      text = String(value)
      let spaces = leading.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
      inset = CGFloat(min(5, spaces / 2)) * 17
    }
  }
  enum Column: Sendable { case leading, center, trailing }
  enum Part: Sendable {
    case list(ListItem)
    case line(String)
    case quote(String)
    case formula(String)
    case table([[String]], [Column])
  }
  static func cells(_ raw: String) -> [String]? {
    let pipe = UInt8(ascii: "|")
    guard raw.utf8.contains(pipe) else { return nil }
    let line = raw.utf8.first == pipe && raw.utf8.last == pipe
      ? raw : raw.trimmingCharacters(in: .whitespacesAndNewlines)

    // An unmatched tick is literal. Only start a code span when a later
    // backtick run has exactly the same length. Index the last such run
    // once, so malformed input cannot make us rescan the rest of the row.
    func runEnd(_ start: String.Index) -> String.Index {
      line[start...].firstIndex { $0 != "`" } ?? line.endIndex
    }
    var lastRun = [Int: String.Index]()
    if line.utf8.contains(UInt8(ascii: "`")) {
      var cursor = line.startIndex
      while let start = line[cursor...].firstIndex(of: "`") {
        cursor = runEnd(start)
        lastRun[line.distance(from: start, to: cursor)] = start
      }
    }

    var math = Formula.spans(line, tableTicks: lastRun).filter(\.closed)[...]
    var result = [String]()
    var cell = ""
    var codeWidth = 0
    var cursor = line.startIndex
    while cursor < line.endIndex {
      if let span = math.first, cursor == span.range.lowerBound {
        cell.append(contentsOf: line[span.range])
        cursor = span.range.upperBound
        math.removeFirst()
        continue
      }
      let ch = line[cursor]
      let next = line.index(after: cursor)
      if ch == "`" {
        let end = runEnd(cursor)
        let count = line.distance(from: cursor, to: end)
        if codeWidth == count {
          codeWidth = 0
        } else if codeWidth == 0, let close = lastRun[count], close > cursor {
          codeWidth = count
        }
        cell.append(contentsOf: line[cursor..<end])
        cursor = end
        continue
      }
      if ch == "\\", next < line.endIndex, codeWidth == 0 || line[next] == "|" {
        if line[next] != "|" { cell.append(ch) }
        cell.append(line[next])
        cursor = line.index(after: next)
        continue
      }
      if ch == "|" && codeWidth == 0 {
        result.append(cell.trimmingCharacters(in: .whitespaces))
        cell = ""
      } else {
        cell.append(ch)
      }
      cursor = next
    }
    guard !result.isEmpty else { return nil }
    if !cell.isEmpty || !line.hasSuffix("|") {
      result.append(cell.trimmingCharacters(in: .whitespaces))
    }
    if line.hasPrefix("|") { result.removeFirst() }
    return result.isEmpty ? nil : result
  }
  private static let cellBreaks = CharacterSet.newlines.union(CharacterSet(charactersIn: "\t"))
  static func singleLineCell(_ value: String) -> String {
    guard value.rangeOfCharacter(from: cellBreaks) != nil else { return value }
    return value.components(separatedBy: cellBreaks).joined(separator: " ")
  }

  static func tsv(_ rows: [[String]], columnCount: Int) -> String {
    // Materialize missing separators on explicit copy only. Bound the
    // amount of padding for pathological sparse input.
    let pad = rows.count * columnCount <= 1_000_000
    return rows.map { row in
      row.map(singleLineCell).joined(separator: "\t") + String(repeating: "\t", count: pad ? max(0, columnCount - row.count) : 0)
    }.joined(separator: "\n")
  }
  private static func paragraphLines(_ text: String) -> [String] {
    let newlines = CharacterSet.newlines
    let needsTrim = text.unicodeScalars.first.map(newlines.contains) == true
      || text.unicodeScalars.last.map(newlines.contains) == true
    if !needsTrim, text.utf8.withContiguousStorageIfAvailable({ bytes in
      guard let base = bytes.baseAddress else { return true }
      return memchr(base, 10, bytes.count) == nil
    }) == true { return [text] }
    // A live suffix usually ends in text. Avoid rebuilding the whole
    // multi-line string when neither end contains a newline.
    var body = needsTrim ? text.trimmingCharacters(in: newlines) : text
    return body.withUTF8 { bytes -> [String]? in
      var result = [String]()
      var from = 0
      for i in bytes.indices where bytes[i] == 10 {
        let crlf = i > from && bytes[i - 1] == 13
        // Repeated CR or a combining mark after CRLF can change Foundation's
        // normalized boundaries. Defer the entire input in those cases.
        if crlf && ((i > from + 1 && bytes[i - 2] == 13)
          || (i + 1 < bytes.count && bytes[i + 1] >= 128)) { return nil }
        result.append(String(decoding: bytes[from..<(crlf ? i - 1 : i)], as: UTF8.self))
        from = i + 1
      }
      result.append(String(decoding: bytes[from...], as: UTF8.self))
      return result
    } ?? text.replacingOccurrences(of: "\r\n", with: "\n")
      .trimmingCharacters(in: .newlines).components(separatedBy: "\n")
  }

  // A marker on its own separates paragraphs inside the same quote.
  private static func quoteLine(_ raw: String) -> Substring? {
    guard raw.utf8.first == UInt8(ascii: ">") || raw.utf8.first == UInt8(ascii: " ") else { return nil }
    let indent = raw.prefix(3).prefix { $0 == " " }
    let line = raw[indent.endIndex...]
    guard line.first == ">" else { return nil }
    let body = line.dropFirst()
    let text = body.first == " " || body.first == "\t" ? body.dropFirst() : body
    return text.allSatisfy(\.isWhitespace) ? "" : text
  }

  // A row's escapes, math and code spans depend only on its exact source.
  // Keep one tokenization per candidate line in the live section, even if a
  // partial delimiter changes how many rows currently belong to the table.
  final class TableStream {
    private var rows: [Int: (source: String, cells: [String]?)] = [:]
    private var lineCount = 0
    #if MARKDOWN_TEST
      private(set) var tokenizations = 0
    #endif

    func reset() {
      rows = [:]
      lineCount = 0
    }

    fileprivate func begin(_ count: Int) {
      if count < lineCount { reset() }
      lineCount = count
    }

    fileprivate func cells(_ source: String, at index: Int) -> [String]? {
      if let hit = rows[index], hit.source.utf8.elementsEqual(source.utf8) { return hit.cells }
      #if MARKDOWN_TEST
        tokenizations += 1
      #endif
      let parsed = ReplyMarkdown.cells(source)
      rows[index] = (source, parsed)
      return parsed
    }
  }

  static func parse(_ text: String, stream: TableStream? = nil) -> [Part] {
    let lines = paragraphLines(text)
    stream?.begin(lines.count)
    func rowCells(_ index: Int) -> [String]? {
      if let stream { return stream.cells(lines[index], at: index) }
      return cells(lines[index])
    }
    var parts = [Part]()
    var i = 0
    while i < lines.count {
      if let first = quoteLine(lines[i]) {
        var body = String(first)
        i += 1
        while i < lines.count, let next = quoteLine(lines[i]) {
          body.append("\n")
          body.append(contentsOf: next)
          i += 1
        }
        let content = body.trimmingCharacters(in: .newlines)
        if !content.isEmpty { parts.append(.quote(content)) }
        continue
      }
      if let block = Formula.block(lines, at: i) {
        parts.append(.formula(block.raw))
        i = block.next
        continue
      }
      // Rule out a table before tokenizing the header. A prose line can
      // contain pipes alongside many kilobytes of otherwise ordinary text.
      guard i + 1 < lines.count, lines[i].utf8.contains(UInt8(ascii: "|")),
        lines[i + 1].utf8.contains(UInt8(ascii: "-")), let rule = rowCells(i + 1),
        rule.allSatisfy({ $0.range(of: "^:?-+:?$", options: .regularExpression) != nil }),
        let header = rowCells(i), header.count == rule.count
      else {
        if let item = ListItem(lines[i]) {
          parts.append(.list(item))
        } else {
          parts.append(.line(lines[i]))
        }
        i += 1
        continue
      }
      let alignments: [Column] = rule.map {
        $0.hasSuffix(":") ? ($0.hasPrefix(":") ? .center : .trailing) : .leading
      }
      var rows = [header]
      i += 2
      while i < lines.count, let row = rowCells(i) {
        if row.count > header.count { break }
        // Preserve sparse source rows. A wide header followed by short
        // rows must not allocate a dense matrix of trailing empty strings.
        rows.append(row)
        i += 1
      }
      parts.append(.table(rows, alignments))
    }
    return parts
  }
  // Linux Foundation can exercise the block and table parser, but lacks
  // the Markdown initializer used to prepare styled runs for display.
  #if !os(Linux)
  static func inline(_ text: String) -> AttributedString {
    (try? AttributedString(markdown: text,
      options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
  }

  static func heading(_ line: String) -> String? {
    ["###### ", "##### ", "#### ", "### ", "## ", "# "].first { line.hasPrefix($0) }
  }

  struct Prepared: Sendable {
    let sections: [String]
    var parts: [String: [Part]] = [:]
    var inline: [String: AttributedString] = [:]
  }

  static func prepare(_ text: String) -> Prepared? {
    #if MARKDOWN_TEST
      precondition(!Thread.isMainThread)
    #endif
    let sections = sections(text)
    var result = Prepared(sections: sections)
    // Limit speculative work for dense source, including sparse tables
    // whose expanded cells can far exceed the original Markdown byte size.
    guard sections.count <= 64,
      text.utf8.lazy.filter({ $0 == 124 || $0 == 10 }).prefix(513).count <= 512
    else { return result }
    func warm(_ value: String) {
      if !value.isEmpty, result.inline.count < 96, result.inline[value] == nil, !Task.isCancelled {
        result.inline[value] = inline(value)
      }
    }
    for (i, section) in sections.enumerated() where i.isMultiple(of: 2) {
      guard !Task.isCancelled else { return nil }
      guard result.parts[section] == nil else { continue }
      let parts = parse(section)
      result.parts[section] = parts
      for part in parts {
        guard !Task.isCancelled else { return nil }
        if result.inline.count == 96 { break }
        switch part {
        case .formula: break
        case .list(let item): warm(item.text)
        case .table(let rows, _):
          for cell in rows.joined() {
            if result.inline.count == 96 || Task.isCancelled { break }
            warm(cell)
          }
        case .quote(let text): warm(text)
        case .line(let line):
          if let prefix = heading(line) { warm(String(line.dropFirst(prefix.count))) }
          else { warm(line) }
        }
      }
    }
    return result
  }
  #endif
}

extension ReplyMarkdown {
  // The opening run and its info line are stable once a newline has arrived.
  // Keep only the currently open block, scoped to its visible streaming row.
  final class LiveFence {
    private var snapshot = ""
    private var parts = [String]()
    private var bodyStart = 0
    private var marker: UInt8 = 0
    #if MARKDOWN_TEST
      private(set) var fullScans = 0
    #endif

    func reset() {
      snapshot = ""
      parts = []
    }

    func sections(_ text: String) -> [String] {
      #if LEGACY_FENCE_BOUNDARY
        return ReplyMarkdown.sections(text)
      #else
        let bytes = text.utf8
        if !parts.isEmpty, SourceText.starts(text, with: snapshot) {
          let old = snapshot.utf8.count
          if bytes.count == old { return parts }
          // A closing run can straddle two appends. Delegate candidate lines,
          // indent validation, marker widths and server corrections to the
          // canonical parser. Ordinary deltas only add literal code.
          var run = 0
          for byte in bytes.dropFirst(old - 2) {
            run = byte == marker ? run + 1 : 0
            if run == 3 { break }
          }
          if run < 3 {
            snapshot = text
            parts[parts.count - 1] = String(decoding: bytes.dropFirst(bodyStart), as: UTF8.self)
            return parts
          }
        }
        #if MARKDOWN_TEST
          fullScans += 1
        #endif
        let result = ReplyMarkdown.sections(text)
        guard result.count.isMultiple(of: 2), let body = result.last, body.utf8.count >= 1024,
          body.contains(where: \.isNewline), let byte = bytes.dropLast(body.utf8.count).last
        else {
          if !parts.isEmpty { reset() }
          return result
        }
        bodyStart = bytes.count - body.utf8.count
        marker = byte
        snapshot = text
        parts = result
        return result
      #endif
    }
  }
}
