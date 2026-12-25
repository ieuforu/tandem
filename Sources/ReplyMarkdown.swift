import Foundation

// Parsing is independent of AppKit. Only immutable values cross the task
// boundary. Fonts, text views, attachments and measurement remain on MainActor.
enum ReplyMarkdown {
  // A live code block can be hundreds of KiB. Look for the ASCII delimiter
  // directly, keeping empty sections so even/odd indices still mean prose/code.
  static func sections(_ text: String) -> [String] {
    let bytes = text.utf8
    let tick = UInt8(ascii: "`")
    var start = bytes.startIndex
    var cursor = start
    var parts = [String]()
    while let next = bytes[cursor...].firstIndex(of: tick) {
      cursor = bytes.index(after: next)
      guard bytes[cursor...].starts(with: [tick, tick]) else { continue }
      parts.append(String(decoding: bytes[start..<next], as: UTF8.self))
      cursor = bytes.index(cursor, offsetBy: 2)
      start = cursor
    }
    if parts.isEmpty { return [text] }
    parts.append(String(decoding: bytes[start...], as: UTF8.self))
    return parts
  }

  struct ListItem: Sendable {
    var marker: String
    var text: String
    var inset: CGFloat
    var task: Bool?
    init?(_ raw: String) {
      let leading = raw.prefix { $0 == " " || $0 == "\t" }
      let line = raw.dropFirst(leading.count)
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
    case table([[String]], [Column])
  }
  static func cells(_ raw: String) -> [String]? {
    let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard line.contains("|") else { return nil }
    var result = [String]()
    var cell = ""
    var escaped = false
    var inCode = false
    for ch in line {
      if escaped {
        if ch != "|" { cell.append("\\") }
        cell.append(ch)
        escaped = false
      } else if ch == "\\" {
        escaped = true
      } else if ch == "|" && !inCode {
        result.append(cell.trimmingCharacters(in: .whitespaces))
        cell = ""
      } else {
        if ch == "`" { inCode.toggle() }
        cell.append(ch)
      }
    }
    if escaped { cell.append("\\") }
    guard !result.isEmpty else { return nil }
    if !cell.isEmpty || !line.hasSuffix("|") {
      result.append(cell.trimmingCharacters(in: .whitespaces))
    }
    if line.hasPrefix("|") { result.removeFirst() }
    return result.isEmpty ? nil : result
  }
  static func tsv(_ rows: [[String]], columnCount: Int) -> String {
    // Materialize missing separators on explicit copy only. Bound the
    // amount of padding for pathological sparse input.
    let pad = rows.count * columnCount <= 1_000_000
    return rows.map { row in
      row.joined(separator: "\t") + String(repeating: "\t", count: pad ? max(0, columnCount - row.count) : 0)
    }.joined(separator: "\n")
  }
  static func parse(_ text: String) -> [Part] {
    let lines: [String]
    // Returning to a live paragraph can deliver thousands of tokens at once.
    // Reuse the source if normalizing CRLF, trimming and splitting are all no-ops.
    if let first = text.unicodeScalars.first, let last = text.unicodeScalars.last,
      !CharacterSet.newlines.contains(first), !CharacterSet.newlines.contains(last),
      text.utf8.withContiguousStorageIfAvailable({ !$0.contains(10) }) == true {
      lines = [text]
    } else {
      lines = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .newlines)
        .components(separatedBy: "\n")
    }
    var parts = [Part]()
    var i = 0
    while i < lines.count {
      guard i + 1 < lines.count, let header = cells(lines[i]), let rule = cells(lines[i + 1]),
        header.count == rule.count,
        rule.allSatisfy({ $0.range(of: "^:?-+:?$", options: .regularExpression) != nil })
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
      while i < lines.count, let row = cells(lines[i]) {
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
        case .list(let item): warm(item.text)
        case .table(let rows, _):
          for cell in rows.joined() {
            if result.inline.count == 96 || Task.isCancelled { break }
            warm(cell)
          }
        case .line(let line):
          if line.hasPrefix("> ") { warm(String(line.dropFirst(2))) }
          else if let prefix = heading(line) { warm(String(line.dropFirst(prefix.count))) }
          else { warm(line) }
        }
      }
    }
    return result
  }
}
