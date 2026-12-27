import Foundation

// A deliberately bounded TeX subset. Unknown macros, unbalanced groups and
// incomplete streaming input keep their original spelling. No macro expansion,
// file access, network requests or WebKit are involved.
enum Formula {
  indirect enum Node: Sendable {
    case text(String, italic: Bool)
    case row([Node])
    case scripts(Node, above: Node?, below: Node?)
    case fraction(Node, Node)
    case root(Node)
    case bar(Node)
    case grid([[Node]], left: String, right: String, aligned: Bool)
  }

  struct Span {
    let range: Range<String.Index>
    let body: String
    let display: Bool
    let closed: Bool
  }

  static func possible(_ text: String) -> Bool {
    text.utf8.contains(36) || text.utf8.contains(92)
  }

  // Character.isNumber also includes 一, 两 and ①, which frequently
  // follow a closing dollar in Chinese prose.
  private static func digit(_ c: Character) -> Bool {
    if let ascii = c.asciiValue { return (48...57).contains(ascii) }
    return c.isNumber && c.unicodeScalars.first?.properties.numericType == .decimal
  }

  // An amount before prose can otherwise consume the opening dollar of
  // the next formula or a dollar in a link. Keep numeric lists like $2,3$.
  private static func priceBeforeProse(_ input: Substring, table: Bool) -> Bool {
    var tail = input.drop(while: digit)
    while let mark = tail.first, mark == "," || mark == ".",
      let next = tail.dropFirst().first, digit(next) {
      tail = tail.dropFirst().drop(while: digit)
    }
    if table && tail == "|" { return true }
    guard let mark = tail.first, "，。；！？：、,.;!?:".contains(mark) else { return false }
    let rest = tail.dropFirst().drop(while: \.isWhitespace)
    guard let c = rest.first else { return "，。；：、".contains(mark) }
    return c.unicodeScalars.first?.properties.isIdeographic == true
      || (c == "[" && rest.contains("](")) || (c.isLetter && rest.last == ":")
  }

  // Scan outside inline code. Treat a closing dollar followed by a digit
  // as the start of another price, e.g. "$5 to $10".
  static func spans(_ text: String, tableTicks: [Int: String.Index]? = nil) -> [Span] {
    guard text.utf8.count <= 65_536, possible(text) else { return [] }
    var result = [Span]()
    var cursor = text.startIndex
    var code = 0
    var afterTicks = cursor
    var ticks = tableTicks
    var skipped = [Int: String.Index]()
    while cursor < text.endIndex || code != 0 {
      if cursor == text.endIndex {
        // An unmatched opener is literal. Revisit its suffix once, using
        // the last skipped run of each width to rule out further misses.
        guard ticks == nil else { break }
        cursor = afterTicks
        ticks = skipped
        code = 0
        continue
      }
      let i = cursor
      let c = text[i]
      cursor = text.index(after: i)
      if c == "\u{60}" {
        var width = 1
        while cursor < text.endIndex, text[cursor] == c {
          width += 1
          cursor = text.index(after: cursor)
        }
        if width == code { code = 0 }
        else if code == 0 {
          if let ticks {
            guard let close = ticks[width], close > i else { continue }
          }
          afterTicks = cursor
          code = width
        } else if ticks == nil { skipped[width] = i }
        continue
      }
      if code != 0 { continue }
      // A dollar pair inside a link destination belongs to the URL. Do
      // not replace it with an invisible character in the Markdown input.
      if c == "]", cursor < text.endIndex, text[cursor] == "(" {
        cursor = text.index(after: cursor)
        var depth = 1
        while cursor < text.endIndex, depth > 0 {
          let next = text[cursor]
          cursor = text.index(after: cursor)
          if next == "(" { depth += 1 }
          if next == ")" { depth -= 1 }
          if next == "\\", cursor < text.endIndex { cursor = text.index(after: cursor) }
        }
        continue
      }
      guard c == "$" || c == "\\", cursor < text.endIndex else { continue }
      let close: String
      if c == "\\" {
        let next = text[cursor]
        cursor = text.index(after: cursor)
        guard next == "(" || next == "[" else { continue }
        close = next == "(" ? "\\)" : "\\]"
      } else if text[cursor] == "$" {
        cursor = text.index(after: cursor)
        close = "$$"
      } else {
        if text[cursor].isWhitespace { continue }
        close = "$"
      }
      let start = cursor
      var end: String.Index?
      while cursor < text.endIndex {
        let here = cursor
        cursor = text.index(after: here)
        let token = text[here]
        if token == "\\" {
          // A stray dollar (e.g. a price) cannot enclose a new TeX span.
          if close == "$", cursor < text.endIndex, text[cursor] == "(" || text[cursor] == "[" {
            cursor = here
            break
          }
          if close.hasPrefix("\\"), text[here...].hasPrefix(close) {
            end = here
            cursor = text.index(after: cursor)
            break
          }
          if cursor < text.endIndex { cursor = text.index(after: cursor) }
        } else if token == "$", close.first == "$" {
          if close == "$$" {
            guard cursor < text.endIndex, text[cursor] == "$" else { continue }
            cursor = text.index(after: cursor)
          } else if here > start, text[text.index(before: here)].isWhitespace ||
              (cursor < text.endIndex && (digit(text[cursor]) || text[cursor] == "$")) {
            cursor = here
            break
          } else if cursor < text.endIndex, digit(text[start]), !text[cursor].isWhitespace,
            priceBeforeProse(text[start..<here], table: tableTicks != nil) {
            // Revisit the prose so the outer scanner can skip link destinations.
            cursor = start
            break
          }
          end = here
          break
        } else if token == "\u{60}" {
          cursor = here
          break
        }
      }
      let display = close == "$$" || close == "\\]"
      if let end, end > start {
        result.append(Span(range: i..<cursor, body: String(text[start..<end]), display: display, closed: true))
      } else if cursor == text.endIndex && (close != "$" || text[start...].hasPrefix("\\")) {
        result.append(Span(range: i..<cursor, body: "", display: display, closed: false))
      }
      if result.count > 64 { return [] }
    }
    return result
  }

  // A display delimiter must occupy the line or enclose the whole block.
  // Cap look-ahead so an unfinished opener cannot consume the rest of a chat.
  static func block(_ lines: [String], at index: Int) -> (raw: String, next: Int)? {
    let line = lines[index]
    guard let first = line.utf8.first, first == 36 || first == 92 || first == 32,
      line.utf8.count <= 4096 else { return nil }
    // Most indented lines are plain text. Avoid allocating a trimmed copy.
    if first == 32 && !possible(line) { return nil }
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    let end: String
    if trimmed.hasPrefix("$$") { end = "$$" }
    else if trimmed.hasPrefix("\\[") { end = "\\]" }
    else { return nil }
    if trimmed.count > 2, trimmed.hasSuffix(end) {
      guard let hit = spans(trimmed).first, hit.closed,
        hit.range == trimmed.startIndex..<trimmed.endIndex else { return nil }
      return (trimmed, index + 1)
    }
    let marker = end == "$$" ? UInt8(ascii: "$") : UInt8(ascii: "]")
    var bytes = trimmed.utf8.count
    for i in (index + 1)..<min(index + 66, lines.count) {
      bytes += lines[i].utf8.count + 1
      if bytes > 4096 { break }
      if lines[i].utf8.contains(marker), lines[i].trimmingCharacters(in: .whitespaces).hasSuffix(end) {
        let raw = lines[index...i].joined(separator: "\n").trimmingCharacters(in: .whitespaces)
        guard let hit = spans(raw).first, hit.closed, hit.range == raw.startIndex..<raw.endIndex
        else { return nil }
        return (raw, i + 1)
      }
    }
    return nil
  }

  static func parse(_ source: String) -> Node? {
    guard source.utf8.count <= 4096 else { return nil }
    let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return nil }
    if text.hasPrefix("\\begin{") {
      for (name, left, right) in [
        ("aligned", "", ""), ("matrix", "", ""), ("pmatrix", "(", ")"),
        ("bmatrix", "[", "]"), ("cases", "{", "")
      ] {
        let head = "\\begin{\(name)}", tail = "\\end{\(name)}"
        guard text.hasPrefix(head), text.hasSuffix(tail) else { continue }
        let body = String(text.dropFirst(head.count).dropLast(tail.count))
        let lines = body.components(separatedBy: "\\\\")
        guard lines.count <= 16 else { return nil }
        var rows = [[Node]]()
        for line in lines {
          let fields = line.components(separatedBy: "&")
          guard fields.count <= 8 else { return nil }
          var row = [Node]()
          for field in fields {
            var parser = Parser(field)
            guard let node = try? parser.row(depth: 0) else { return nil }
            row.append(node)
          }
          rows.append(row)
        }
        return .grid(rows, left: left, right: right, aligned: name == "aligned")
      }
      return nil
    }
    var parser = Parser(text)
    return try? parser.row(depth: 0)
  }

  private struct Parser {
    enum Failure: Error { case unsupported }
    var input: Substring
    var budget = 512
    init(_ text: String) { input = text[...] }

    static let symbols = [
      "alpha":"α", "beta":"β", "gamma":"γ", "delta":"δ", "epsilon":"ϵ", "varepsilon":"ε",
      "zeta":"ζ", "eta":"η", "theta":"θ", "vartheta":"ϑ", "iota":"ι", "kappa":"κ", "lambda":"λ",
      "mu":"μ", "nu":"ν", "xi":"ξ", "pi":"π", "rho":"ρ", "sigma":"σ", "tau":"τ", "upsilon":"υ",
      "phi":"ϕ", "varphi":"φ", "chi":"χ", "psi":"ψ", "omega":"ω", "Gamma":"Γ", "Delta":"Δ",
      "Theta":"Θ", "Lambda":"Λ", "Xi":"Ξ", "Pi":"Π", "Sigma":"Σ", "Phi":"Φ", "Psi":"Ψ", "Omega":"Ω",
      "infty":"∞", "partial":"∂", "nabla":"∇", "sum":"∑", "prod":"∏", "int":"∫", "iint":"∬",
      "oint":"∮", "pm":"±", "mp":"∓", "times":"×", "div":"÷", "cdot":"⋅", "circ":"∘", "neq":"≠",
      "ne":"≠", "le":"≤", "ge":"≥", "leq":"≤", "geq":"≥", "approx":"≈", "equiv":"≡", "sim":"∼",
      "to":"→", "rightarrow":"→", "leftarrow":"←", "Rightarrow":"⇒", "in":"∈", "notin":"∉",
      "subset":"⊂", "subseteq":"⊆", "cup":"∪", "cap":"∩", "forall":"∀", "exists":"∃", "emptyset":"∅",
      "ldots":"…", "cdots":"⋯", "dots":"…", "langle":"⟨", "rangle":"⟩", "vert":"|", "Vert":"‖",
      "{":"{", "}":"}", "$":"$", "%":"%", "_":"_", "|":"‖", ",":" ", ";":" ", " ":" ", "quad":" ",
      "qquad":"  ", "!":""
    ]

    mutating func spaces() {
      while input.first?.isWhitespace == true { input.removeFirst() }
    }

    mutating func row(depth: Int) throws -> Node {
      guard depth <= 24 else { throw Failure.unsupported }
      var nodes = [Node]()
      spaces()
      while let first = input.first, first != "}" {
        let base = try atom(depth: depth)
        var above: Node?, below: Node?
        spaces()
        while let script = input.first, script == "_" || script == "^" {
          input.removeFirst()
          let value = try atom(depth: depth + 1)
          if script == "^", above == nil { above = value }
          else if script == "_", below == nil { below = value }
          else { throw Failure.unsupported }
          spaces()
        }
        if above != nil || below != nil {
          nodes.append(.scripts(base, above: above, below: below))
        } else { nodes.append(base) }
      }
      guard !nodes.isEmpty, depth > 0 || input.isEmpty else { throw Failure.unsupported }
      return .row(nodes)
    }

    mutating func atom(depth: Int) throws -> Node {
      spaces()
      budget -= 1
      guard depth <= 24, budget >= 0, let first = input.popFirst() else { throw Failure.unsupported }
      if first == "{" {
        let node = try row(depth: depth + 1)
        guard input.popFirst() == "}" else { throw Failure.unsupported }
        return node
      }
      guard !"}^_&$%#".contains(first) else { throw Failure.unsupported }
      guard first == "\\" else {
        return .text(first == "-" ? "−" : String(first), italic: first.isASCII && first.isLetter)
      }
      guard let next = input.first else { throw Failure.unsupported }
      let word = next.isASCII && next.isLetter ? input.prefix { $0.isASCII && $0.isLetter } : input.prefix(1)
      input.removeFirst(word.count)
      let command = String(word)
      switch command {
      case "frac", "tfrac", "dfrac":
        let top = try atom(depth: depth + 1)
        return .fraction(top, try atom(depth: depth + 1))
      case "sqrt":
        spaces()
        guard input.first != "[" else { throw Failure.unsupported }
        return .root(try atom(depth: depth + 1))
      case "bar", "overline": return .bar(try atom(depth: depth + 1))
      case "left", "right", "displaystyle": return try atom(depth: depth + 1)
      case "text", "mathrm", "operatorname", "mathbb":
        spaces()
        guard input.popFirst() == "{", let end = input.firstIndex(of: "}") else { throw Failure.unsupported }
        let plain = String(input[..<end])
        input = input[input.index(after: end)...]
        guard !plain.contains(where: { "{\\".contains($0) }) else { throw Failure.unsupported }
        if command == "mathbb" {
          let names = ["R":"ℝ", "C":"ℂ", "Q":"ℚ", "Z":"ℤ", "N":"ℕ", "P":"ℙ"]
          guard let name = names[plain] else { throw Failure.unsupported }
          return .text(name, italic: false)
        }
        return .text(plain, italic: false)
      case "sin", "cos", "tan", "log", "ln", "exp", "max", "min", "lim", "det":
        return .text(command + " ", italic: false)
      default:
        guard let symbol = Self.symbols[command] else { throw Failure.unsupported }
        return .text(symbol, italic: false)
      }
    }
  }
}

#if canImport(AppKit)
import AppKit
import CoreText

extension NSAttributedString.Key {
  static let formulaSource = NSAttributedString.Key("Tandem.formulaSource")
}

// Coordinates are relative to the baseline, with positive y upward.
// Layout and paint share the same font metrics at each nesting level.
private struct FormulaBox: Sendable {
  enum Mark: Sendable {
    case glyph(String, CGFloat, Bool)
    case rule(CGRect)
    case radical(CGFloat, CGFloat)
  }
  var width: CGFloat = 0
  var rise: CGFloat = 0
  var fall: CGFloat = 0
  var marks: [(CGPoint, Mark)] = []

  mutating func place(_ box: Self, x: CGFloat, y: CGFloat = 0) {
    width = max(width, x + box.width)
    rise = max(rise, y + box.rise)
    fall = max(fall, box.fall - y)
    for (p, mark) in box.marks { marks.append((CGPoint(x: p.x + x, y: p.y + y), mark)) }
  }

  static func line(_ text: String, _ size: CGFloat, _ italic: Bool) -> CTLine {
    let name = italic ? "TimesNewRomanPS-ItalicMT" : "TimesNewRomanPSMT"
    let value = NSAttributedString(string: text, attributes: [
      .font: CTFontCreateWithName(name as CFString, size, nil),
      NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
    ])
    return CTLineCreateWithAttributedString(value)
  }

  static func glyph(_ text: String, _ size: CGFloat, _ italic: Bool = false) -> Self {
    if text.isEmpty { return Self() }
    let line = line(text, size, italic)
    var rise: CGFloat = 0, fall: CGFloat = 0
    let advance = CGFloat(CTLineGetTypographicBounds(line, &rise, &fall, nil))
    let space: CGFloat = ["+", "−", "=", "≤", "≥", "≠", "≈", "±", "×", "⋅", "→", "∈", "<", ">"].contains(text)
      ? size * 0.14 : 0
    return Self(width: advance + space * 2 + (italic ? size * 0.045 : 0), rise: rise, fall: fall,
      marks: [(CGPoint(x: space, y: 0), .glyph(text, size, italic))])
  }

  static func layout(_ node: Formula.Node, size: CGFloat) -> Self {
    let reduced = max(9, size * 0.73)
    var box = Self()
    switch node {
    case .text(let text, let italic):
      return glyph(text, ["∑", "∫", "∏"].contains(text) ? size * 1.22 : size, italic)
    case .row(let nodes):
      for item in nodes { box.place(layout(item, size: size), x: box.width) }
    case .scripts(let base, let above, let below):
      box = layout(base, size: size)
      let x = box.width + 0.6
      if let above {
        let top = layout(above, size: reduced)
        box.place(top, x: x, y: max(size * 0.48, box.rise - top.rise * 0.5))
      }
      if let below {
        let bottom = layout(below, size: reduced)
        box.place(bottom, x: x, y: -max(size * 0.28, bottom.rise - size * 0.15))
      }
    case .fraction(let a, let b):
      let top = layout(a, size: max(10, size * 0.87))
      let bottom = layout(b, size: max(10, size * 0.87))
      let w = max(top.width, bottom.width) + size * 0.5
      let y = size * 0.25
      box.place(top, x: (w - top.width) / 2, y: y + top.fall + 1.8)
      box.place(bottom, x: (w - bottom.width) / 2, y: y - bottom.rise - 1.8)
      box.width = w
      box.marks.append((.zero, .rule(CGRect(x: 1, y: y - 0.5, width: w - 2, height: 1))))
    case .root(let value):
      box.place(layout(value, size: size), x: size * 0.86)
      box.rise += 2
      box.width += 2
      box.marks.append((CGPoint(x: 0, y: -box.fall), .radical(size, box.rise + box.fall)))
      box.marks.append((.zero, .rule(CGRect(x: size * 0.75, y: box.rise - 0.5,
        width: box.width - size * 0.75, height: 1))))
    case .bar(let value):
      box = layout(value, size: size)
      box.rise += 2
      box.marks.append((.zero, .rule(CGRect(x: 0, y: box.rise, width: box.width, height: 1))))
    case .grid(let input, let left, let right, let aligned):
      let cells = input.map { row in row.map { layout($0, size: size * 0.93) } }
      let widths = (0..<(cells.map(\.count).max() ?? 0)).map { column in
        cells.compactMap { $0.indices.contains(column) ? $0[column].width : nil }.max() ?? 0
      }
      let spacing = size * 0.32
      let height = cells.reduce(-spacing) { total, row in
        total + (row.map(\.rise).max() ?? 0) + (row.map(\.fall).max() ?? 0) + spacing
      }
      let bracketSize = height * 1.08
      box.place(glyph(left, bracketSize), x: 0, y: size * 0.24 - bracketSize * 0.25)
      let start = box.width
      var y = height / 2 + size * 0.24
      for row in cells {
        y -= row.map(\.rise).max() ?? 0
        var x = start
        for (c, cell) in row.enumerated() {
          let extra = widths[c] - cell.width
          let offset = aligned ? (c.isMultiple(of: 2) ? extra : 0) : extra / 2
          box.place(cell, x: x + offset, y: y)
          x += widths[c] + (aligned ? 1 : size * 0.8)
        }
        y -= (row.map(\.fall).max() ?? 0) + spacing
      }
      box.place(glyph(right, bracketSize), x: box.width)
    }
    return box
  }

  func draw(_ context: CGContext) {
    context.setFillColor(NSColor.labelColor.cgColor)
    context.setStrokeColor(NSColor.labelColor.cgColor)
    context.setLineWidth(1)
    context.textMatrix = .identity
    for (point, mark) in marks {
      switch mark {
      case .glyph(let text, let size, let italic):
        context.textPosition = point
        CTLineDraw(Self.line(text, size, italic), context)
      case .rule(let rect): context.fill(rect.offsetBy(dx: point.x, dy: point.y))
      case .radical(let em, let height):
        let x = point.x, y = point.y
        context.move(to: CGPoint(x: x, y: y + em * 0.49))
        context.addLine(to: CGPoint(x: x + em * 0.2, y: y + em * 0.58))
        context.addLine(to: CGPoint(x: x + em * 0.42, y: y))
        context.addLine(to: CGPoint(x: x + em * 0.75, y: y + height))
        context.strokePath()
      }
    }
  }
}

extension Formula {
  @MainActor static func typeset(_ source: String, span: Span, compact: Bool = false) -> NSAttributedString? {
    guard span.closed, let node = parse(span.body) else { return nil }
    let box = FormulaBox.layout(node, size: span.display ? 19 : 16)
    let width = ceil(box.width) + 5, height = ceil(box.rise + box.fall) + 4
    guard width > 5, width <= 4096, height <= 512, width * height <= 512_000 else { return nil }
    let limit: CGFloat = compact ? 18 : (span.display ? 512 : 90)
    let scale = min(1, limit / height)
    guard scale >= 0.60 else { return nil }
    let size = NSSize(width: ceil(width * scale), height: ceil(height * scale))
    let image = NSImage(size: size, flipped: false) { _ in
      guard let context = NSGraphicsContext.current?.cgContext else { return false }
      context.saveGState()
      defer { context.restoreGState() }
      context.scaleBy(x: scale, y: scale)
      context.translateBy(x: 2, y: 2 + box.fall)
      box.draw(context)
      return true
    }
    image.accessibilityDescription = source
    let attachment = NSTextAttachment()
    attachment.image = image
    attachment.bounds = CGRect(x: 0, y: -(2 + box.fall) * scale, width: size.width, height: size.height)
    let result = NSMutableAttributedString(attachment: attachment)
    result.addAttribute(.formulaSource, value: source, range: NSRange(location: 0, length: result.length))
    return result
  }
}
#endif
