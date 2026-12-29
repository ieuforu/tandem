import AppKit
import Combine
import SwiftUI

#if LIVE
  @testable import TandemCore
#endif

// Keep one selectable TextKit document through Markdown closure, the short
// paragraph cutoff and completion. Only the temporary ink is interpolated.
struct StreamLine: View, Animatable {
  var run: SelectableRun
  var animatableData: Double

  var body: some View {
    var content = run
    if animatableData < Double(run.value.length) { content.ink = animatableData }
    return content
  }

  // Advance by composed characters, not individual UTF-16 units. A burst
  // shares one dim span after the leading edge instead of one draw per glyph.
  static func fade(_ view: SelectionView, from start: Int, visible: Double) -> NSRange? {
    guard let manager = view.layoutManager, let storage = view.textStorage,
      view.selectedRange().length == 0 else { return nil }
    let text = storage.string as NSString
    // A new scalar may extend the old last grapheme. Leave it settled.
    let seam = start > 0 ? NSMaxRange(text.rangeOfComposedCharacterSequence(at: start - 1)) : 0
    let first = max(seam, text.length - 48, Int(visible))
    guard first < text.length else { return nil }
    var edge = text.rangeOfComposedCharacterSequence(at: first)
    let range = NSRange(location: edge.location, length: text.length - edge.location)
    while true {
      let dim = min(1, (Double(NSMaxRange(edge)) - visible) / 2)
      if dim == 1 { edge.length = text.length - edge.location }
      storage.enumerateAttributes(in: edge) { attrs, part, _ in
        guard attrs[.link] == nil, attrs[.attachment] == nil,
          let color = attrs[.foregroundColor] as? NSColor else { return }
        let ink = color.withAlphaComponent(color.alphaComponent * (1 - 0.52 * dim))
        manager.addTemporaryAttribute(.foregroundColor, value: ink, forCharacterRange: part)
      }
      let next = NSMaxRange(edge)
      if next == text.length { return range }
      edge = text.rangeOfComposedCharacterSequence(at: next)
    }
  }
}
extension NSColor {
  fileprivate static let tandemFunction = NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
      ? NSColor(srgbRed: 0.48, green: 0.82, blue: 0.88, alpha: 1)
      : NSColor(srgbRed: 0.19, green: 0.41, blue: 0.46, alpha: 1)
  }
  fileprivate static let tandemLiteral = NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
      ? NSColor(srgbRed: 1, green: 0.70, blue: 0.42, alpha: 1)
      : NSColor(srgbRed: 0.60, green: 0.26, blue: 0.07, alpha: 1)
  }
  fileprivate static let tandemKeyword = NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
      ? NSColor(srgbRed: 0.93, green: 0.61, blue: 0.94, alpha: 1)
      : NSColor(srgbRed: 0.51, green: 0.21, blue: 0.50, alpha: 1)
  }
}

// Keep ordinary code and tables in the vertical scroll view. Only install
// a nested scroll view (and its gesture handling) for genuinely wide content.
private struct OverflowScroll<Content: View>: View {
  @ViewBuilder var content: Content
  var body: some View {
    ViewThatFits(in: .horizontal) {
      content.fixedSize(horizontal: true, vertical: false)
      ScrollView(.horizontal) { content }
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
}

extension Line {
  // Codex steers can add a user item inside one turn. Unscoped ACP
  // messages instead belong to the interval between two user prompts.
  func belongsToReply(endingAt answer: Line) -> Bool {
    if kind == .tool { return true }
    if let turn = answer.activityTurn {
      return activityTurn?.utf8.elementsEqual(turn.utf8) == true
    }
    return kind != .user && activityTurn == nil
  }
}

@MainActor enum MessageClipboard {
  // Resolve the original messages on click, not the visible Markdown
  // slices. Never retain a second copy of a long turn while it streams.
  static func copyReply(endingAt id: String, in chat: Chat, to board: NSPasteboard) -> Bool {
    let lines = chat.lines
    guard let end = lines.firstIndex(where: { SourceText.identical($0.id, id) }),
      lines[end].kind == .agent else { return false }
    let answer = lines[end]
    var start = end
    while start > 0, lines[start - 1].belongsToReply(endingAt: answer) { start -= 1 }
    var completion = Line.BrowserCompletion()
    var seen = Set<String>()
    let parts = lines[start...end].compactMap { line -> String? in
      guard line.kind == .agent, !line.text.isEmpty, seen.insert(line.id).inserted,
        !chat.codex || completion.title(of: line) == nil else { return nil }
      return line.text
    }
    return copy(parts.joined(separator: "\n\n"), to: board)
  }

  static func copy(_ text: String, to board: NSPasteboard) -> Bool {
    guard !text.isEmpty else { return false }
    board.clearContents()
    return board.setString(text, forType: .string)
  }
  static func copy(_ photos: [Attachment], to board: NSPasteboard) -> Bool {
    // A saved attachment may no longer decode. Prepare the entire batch
    // before taking ownership of the pasteboard, including repeated images.
    guard !photos.isEmpty else { return false }
    var images = [NSImage]()
    for photo in photos {
      guard let image = photo.image, image.isValid else { return false }
      images.append(image)
    }
    board.clearContents()
    return board.writeObjects(images)
  }
  static func copy(_ row: Line, to board: NSPasteboard) -> Bool {
    row.text.isEmpty ? copy(row.photos, to: board) : copy(row.text, to: board)
  }
}

// Two offset rounded squares. Stop the back outline at the front sheet
// so the overlap works on glass, code blocks and both window appearances.
private struct CopyGlyph: Shape {
  func path(in rect: CGRect) -> Path {
    var path = Path()
    path.addRoundedRect(in: CGRect(x: 1.25, y: 7, width: 15.75, height: 15.75),
      cornerSize: CGSize(width: 4, height: 4))
    path.move(to: CGPoint(x: 7, y: 7))
    path.addArc(tangent1End: CGPoint(x: 7, y: 1.25), tangent2End: CGPoint(x: 22.75, y: 1.25), radius: 4)
    path.addArc(tangent1End: CGPoint(x: 22.75, y: 1.25), tangent2End: CGPoint(x: 22.75, y: 17), radius: 4)
    path.addArc(tangent1End: CGPoint(x: 22.75, y: 17), tangent2End: CGPoint(x: 17, y: 17), radius: 4)
    path.addLine(to: CGPoint(x: 17, y: 17))
    return path.applying(CGAffineTransform(translationX: rect.minX, y: rect.minY)
      .scaledBy(x: rect.width / 24, y: rect.height / 24))
  }
}

// Keep feedback local to the control, without replacing the document
// or changing its selection.
struct ClipboardButton: View {
  let title: String
  var iconSize: CGFloat = 14
  let write: () -> Bool
  @State private var copied: Bool?
  var body: some View {
    let name = copied.map { $0 ? "已复制" : "复制失败" } ?? title
    Button { copied = write() } label: {
      Label { Text(name) } icon: {
        if let copied {
          Group {
            if copied { Image(systemName: "checkmark").foregroundStyle(.tint) }
            else { Image(systemName: "exclamationmark.circle").foregroundStyle(.orange) }
          }.task(id: copied) {
            do { try await Task.sleep(for: .seconds(1.2)) } catch { return }
            self.copied = nil
          }
        } else {
          CopyGlyph().stroke(style: StrokeStyle(lineWidth: iconSize / 11, lineCap: .round))
            .frame(width: iconSize, height: iconSize)
        }
      }
    }
    .help(name).accessibilityLabel(name)
    .onDisappear { copied = nil }
  }
}

private struct CopyIconStyle: ButtonStyle {
  var side: CGFloat = 20
  private var motion = InterfaceMotion()
  @State private var hovered = false

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .labelStyle(.iconOnly)
      .font(.system(size: 12, weight: .medium))
      .foregroundStyle(hovered ? Color.primary : Color.secondary)
      .frame(width: side, height: side)
      .background(.primary.opacity(configuration.isPressed ? 0.15 : hovered ? 0.08 : 0),
        in: RoundedRectangle(cornerRadius: 5))
      .contentShape(Rectangle())
      .animation(motion.feedback, value: hovered)
      .onHover { hovered = $0 }
  }
}

struct ReplyFooter: View {
  let chat: Chat
  let messageID: String
  let turn: String
  static let clock = Date.VerbatimFormatStyle(
    format: "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)",
    timeZone: .autoupdatingCurrent, calendar: .autoupdatingCurrent)

  var completedAt: Date? {
    #if LEGACY_REPLY_TIME
      Timeline.memory(chat.id).liveCompletionTimes[turn]
    #else
      chat.completionTimes[turn]
    #endif
  }
  var body: some View {
    HStack(spacing: 6) {
      ClipboardButton(title: "复制整条回复", iconSize: 16) {
        MessageClipboard.copyReply(endingAt: messageID, in: chat, to: .general)
      }
      .id(messageID)
      .buttonStyle(CopyIconStyle(side: 24))
      .accessibilityIdentifier("reply.copy")
      if let completedAt {
        Text(verbatim: completedAt.formatted(Self.clock))
          .font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
          .lineLimit(1)
          .help(completedAt.formatted(date: .long, time: .standard))
          .accessibilityLabel("回复完成时间")
          .accessibilityValue(Text(completedAt, style: .time))
      }
    }
  }
}

// Markdown slices live in separate hosting views. Share just the current
// target within one transcript, never the chat or its rendered content.
@MainActor @Observable final class MessageHover {
  enum Target: Equatable {
    case user(String)
    case turn(Substring)
    case unscoped(String?)

    // Match the byte boundaries used by belongsToReply and copyReply.
    // Canonically equivalent IDs can still refer to different turns.
    static func == (lhs: Self, rhs: Self) -> Bool {
      switch (lhs, rhs) {
      case (.turn(let a), .turn(let b)): a.utf8.elementsEqual(b.utf8)
      case (.user(let a), .user(let b)), (.unscoped(let a?), .unscoped(let b?)): SourceText.identical(a, b)
      case (.unscoped(nil), .unscoped(nil)): true
      default: false
      }
    }
  }
  private(set) var active: Target?
  @ObservationIgnored private var owner: UUID?

  func clear() {
    owner = nil
    if active != nil { active = nil }
  }

  func tracking(_ target: Target, owner token: UUID) -> Binding<Bool> {
    Binding(get: { self.owner == token }, set: { inside in
      // AppKit can deliver the old slice's exit after the new one's enter.
      guard inside || self.owner == token else { return }
      self.owner = inside ? token : nil
      let next = inside ? target : nil
      if self.active != next { self.active = next }
    })
  }
}

// Reserve the same 24 pt hit target on both sides. Keep the tracking area
// continuous from the message through the gap to its button.
struct MessageActions<Footer: View>: View {
  let hover: MessageHover
  let target: MessageHover.Target
  let alignment: Alignment
  var hasFooter = true
  @ViewBuilder let footer: () -> Footer
  @State private var token = UUID()
  private var motion = InterfaceMotion()
  @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

  var body: some View {
    let inside = hover.tracking(target, owner: token)
    let visible = hasFooter && (voiceOver || hover.active == target)
    HoverRegion(inside: inside, message: true)
      .id(token)
      .overlay(alignment: alignment) {
        if visible { footer().transition(.opacity) }
      }
      .animation(motion.feedback, value: visible)
      .onChange(of: target) {
        // A posted prompt can keep its landing host but acquire a new ID.
        // Recheck the pointer in the new bounds, just as on first mount.
        guard inside.wrappedValue else { return }
        inside.wrappedValue = false
        token = UUID()
      }
      .onDisappear { inside.wrappedValue = false }
  }
}

struct RichReply: View {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var preview: ReplyLink.Preview?
  private typealias Part = ReplyMarkdown.Part
  let text: String
  var project: String? = nil
  var streaming = false
  var columnWidth: CGFloat?
  var paragraphBuffer: ParagraphBuffer?
  var chat: Chat? = nil
  private static let inlineMemo = RenderMemo<AttributedString>(count: 2048, bytes: 4 << 20)
  private static let syntaxMemo = RenderMemo<AttributedString>(count: 96, bytes: 12 << 20)
  private static let partsMemo = RenderMemo<[Part]>(count: 600, bytes: 4 << 20)
  private static let sectionsMemo = RenderMemo<[String]>(count: 400, bytes: 4 << 20)
  static func parsedInline(_ text: String) -> AttributedString {
    inlineMemo.value(text) { ReplyMarkdown.inline(text) }
  }
  private static func parse(_ text: String) -> [Part] {
    partsMemo.value(text) { ReplyMarkdown.parse(text) }
  }

  // Nearest first. Keep a single worker across scrolling bursts, replace pending
  // work, and keep the current parse alive when the request windows overlap.
  private static var pending: [String] = []
  private struct Prepared: Sendable {
    let markdown: ReplyMarkdown.Prepared
    var syntax = [String: AttributedString]()
  }
  private static var active: (text: String, task: Task<Prepared?, Never>)?
  // A retiring feed may detach after the next tab has started warming.
  // Transfer ownership even when the two windows share the active parse.
  private static weak var prefetchOwner: FeedScroll?
  @MainActor static func cancelPrefetch(for owner: FeedScroll) {
    guard prefetchOwner === owner else { return }
    prefetchOwner = nil
    pending.removeAll()
    active?.task.cancel()
  }
  @MainActor static func prefetch(_ texts: [String], owner: FeedScroll? = nil) {
    prefetchOwner = owner
    var seen = Set<String>()
    pending = texts.prefix(6).filter {
      !$0.isEmpty && $0.utf8.count <= 16384 && seen.insert($0).inserted && sectionsMemo[$0] == nil
    }
    if let active {
      if !seen.contains(active.text) { active.task.cancel() }
      return
    }
    prepareNext()
  }
  private static func prepareNext() {
    while !pending.isEmpty {
      let text = pending.removeFirst()
      guard sectionsMemo[text] == nil else { continue }
      let task = Task.detached(priority: .utility) { () -> Prepared? in
        guard let markdown = ReplyMarkdown.prepare(text) else { return nil }
        var result = Prepared(markdown: markdown)
        // Match CodeDocument's history path. Don't speculate on an open
        // fence, or let a reply with many snippets monopolize the worker.
        for i in stride(from: 1, to: markdown.sections.count - 1, by: 2) {
          guard !Task.isCancelled else { return nil }
          let code = codeParts(markdown.sections[i]).body
          // Swift dictionaries equate canonical spellings. Keep the first
          // key and its own ranges together. Other spellings warm on demand.
          if !code.isEmpty, code.utf8.count < 1200, result.syntax[code] == nil {
            result.syntax[code] = colorize(code)
          }
          if result.syntax.count >= 3 { break }
        }
        return result
      }
      active = (text, task)
      Task { @MainActor in
        if let prepared = await task.value, !task.isCancelled, sectionsMemo[text] == nil {
          for (key, value) in prepared.markdown.parts { partsMemo[key] = value }
          for (key, value) in prepared.markdown.inline { inlineMemo[key] = value }
          for (key, value) in prepared.syntax { syntaxMemo[key] = value }
          sectionsMemo[text] = prepared.markdown.sections
        }
        active = nil
        prepareNext()
      }
      return
    }
  }
  #if MARKDOWN_TEST || SCROLL_TEST
    static func warmed(_ text: String, inline: String) -> Bool {
      sectionsMemo[text] != nil && partsMemo[text] != nil && inlineMemo[inline] != nil
    }
    static func warmedCode(_ text: String) -> Bool { syntaxMemo[text] != nil }
    static var workerBusy: Bool { active != nil }
  #endif
  nonisolated private static let lexer: NSRegularExpression? = {
    let pattern =
      ##"(?m)(?://[^\n]*|#[^\n]*|"(?:\\.|[^"\\])*"|'[^'\n]*'|\b(?:actor|enum|extension|typealias|protocol|throws|static|override|final|mutating|yield|export|interface|type|match|impl|fn|pub|var|let|func|return|import|from|if|else|guard|async|await|class|def|struct|for|in|while|switch|case|public|private|const|function|throw|try|true|false|null|nil|int|void|[0-9]+)\b|(\b[A-Za-z_][A-Za-z_0-9]*)(?=\s*\())"##
    return try? NSRegularExpression(pattern: pattern)
  }()
  static func highlight(_ s: String) -> AttributedString {
    if let hit = syntaxMemo[s] { return hit }
    let value = colorize(s)
    syntaxMemo[s] = value
    return value
  }
  struct Token: Sendable {
    enum Kind: Sendable { case function, comment, literal, keyword }
    let range: NSRange
    let kind: Kind
    var color: NSColor {
      switch kind {
      case .function: .tandemFunction
      case .comment: .secondaryLabelColor
      case .literal: .tandemLiteral
      case .keyword: .tandemKeyword
      }
    }
  }
  nonisolated static func tokens(_ s: String) -> [Token] {
    guard s.utf8.count < 60_000, let lexer, !Task.isCancelled else { return [] }
    let source = s as NSString
    var result = [Token]()
    for match in lexer.matches(in: s, range: NSRange(location: 0, length: source.length)) {
      if Task.isCancelled { return [] }
      let kind: Token.Kind
      if match.range(at: 1).location != NSNotFound { kind = .function }
      else {
        switch source.character(at: match.range.location) {
        case 47, 35: kind = .comment  // / or #
        case 34, 39: kind = .literal  // double or single quote
        default: kind = .keyword
        }
      }
      result.append(Token(range: match.range, kind: kind))
    }
    return result
  }
  nonisolated static func colorize(_ s: String) -> AttributedString {
    var result = AttributedString(s)
    for token in tokens(s) {
      guard let r = Range(token.range, in: s), let range = Range(r, in: result) else { continue }
      result[range].foregroundColor = Color(nsColor: token.color)
    }
    return result
  }
  enum CodeEnd: Sendable {
    case closed, streaming, unterminated
    init(last: Bool, streaming: Bool) {
      // A closing marker always leaves a prose section, even when empty.
      if !last { self = .closed }
      else { self = streaming ? .streaming : .unterminated }
    }
  }
  // A live code section is the exact suffix following the opening run.
  // Recover its marker without searching the code or scanning earlier blocks.
  nonisolated static func openMarker(in text: String, tail: String) -> Character {
    text.utf8.dropLast(tail.utf8.count).last == UInt8(ascii: "~") ? "~" : "`"
  }
  nonisolated static func codeParts(_ s: String, end: CodeEnd = .closed, marker: Character = "`")
    -> (name: String, body: String) {
    guard let newline = s.firstIndex(where: \.isNewline) else {
      // Stopping during the opening line must not turn its label into code.
      return end != .closed && !s.isEmpty ? (s, "") : ("代码", s)
    }
    let name = newline == s.startIndex ? "代码" : String(s[..<newline])
    var raw = s[s.index(after: newline)...]
    // A closing run of any width may arrive one character at a time, optionally
    // indented. Inspect only the pending suffix. A literal run is restored
    // once its line continues, ends, or the message settles.
    if end == .streaming, raw.last == marker || raw.last == " " {
      var prefix = raw
      while prefix.last == marker { prefix.removeLast() }
      for _ in 0..<3 where prefix.last == " " { prefix.removeLast() }
      if prefix.isEmpty || prefix.last?.isNewline == true { raw = prefix }
    }
    // Without a closing marker the final newline belongs to the code.
    if end != .unterminated, raw.last?.isNewline == true { raw.removeLast() }
    return (name, String(raw))
  }

  private struct CodeBlock: View {
    let source: String
    let end: CodeEnd
    let marker: Character
    @AppStorage("Tandem.showCodeNumbers") private var showNumbers = false

    var body: some View {
      let (name, body) = RichReply.codeParts(source, end: end, marker: marker)
      let language =
        [
          "cpp": "C++", "c++": "C++", "swift": "Swift", "typescript": "TypeScript",
          "js": "JavaScript", "go": "Go", "rust": "Rust", "python": "Python",
        ][name.lowercased()] ?? name
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          Button {
            showNumbers.toggle()
          } label: {
            HStack(spacing: 6) {
              Image(
                systemName: showNumbers ? "list.number" : "chevron.left.forwardslash.chevron.right"
              )
              .font(.system(size: 12))
              Text(language).lineLimit(1).truncationMode(.tail)
            }.font(.system(size: 13)).foregroundStyle(.secondary)
          }.buttonStyle(.plain).help(showNumbers ? "隐藏行号" : "显示行号")
          Spacer()
          ClipboardButton(title: "复制代码") { MessageClipboard.copy(body, to: .general) }
            .buttonStyle(CopyIconStyle())
        }
        OverflowScroll {
          CodeDocument(text: body, closed: end != .streaming, showNumbers: showNumbers).fixedSize()
        }
      }.padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 14).background(
        .primary.opacity(0.046), in: RoundedRectangle(cornerRadius: 13)
      )
    }
  }
  private func heading(_ line: String, size: CGFloat, position: ReplyPosition) -> some View {
    SelectableRun(value: ReplyTypography.heading(line, size: size, width: columnWidth), project: project,
      position: position).fixedSize(horizontal: false, vertical: true)
  }

  private func equation(_ source: String) -> some View {
    let value = ReplyTypography.prose(source)
    let attachment = value.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment
    return VStack(alignment: .leading, spacing: 0) {
      if let attachment {
        OverflowScroll {
          SelectableRun(value: value, project: project)
            .frame(width: ceil(attachment.bounds.width) + 4)
            .fixedSize(horizontal: false, vertical: true)
        }
      } else {
        SelectableRun(value: ReplyTypography.plain(source), project: project)
          .fixedSize(horizontal: false, vertical: true)
      }
    }.padding(.horizontal, 14).padding(.vertical, 10)
      .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
  }
  // Scope the snapshot to this table's position, and release it as soon
  // as the reply settles or its host leaves the timeline.
  private struct LiveTable<Content: View>: View {
    @State private var buffer = ReplyTypography.TableBuffer()
    let render: (ReplyTypography.TableBuffer) -> Content
    var body: some View { render(buffer) }
  }
  @ViewBuilder private func table(_ rows: [[String]], _ columns: [ReplyMarkdown.Column]) -> some View {
    if streaming {
      LiveTable { buffer in
        tableDocument(ReplyTypography.table(rows, columns, streaming: true, buffer: buffer))
      }
    } else {
      tableDocument(ReplyTypography.table(rows, columns))
    }
  }
  private func tableDocument(_ grid: ReplyTypography.Table) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      let content = SelectableRun(value: grid.text, project: project, appending: streaming && grid.tabularRows > 0,
        tableWidth: grid.width, tabularRows: grid.tabularRows)
        .frame(width: grid.width)
        .fixedSize(horizontal: false, vertical: true)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.14))
          .allowsHitTesting(false))
      // Timeline already knows both widths. Avoid asking ViewThatFits to
      // create and measure alternative subtrees on every scroll-in.
      if let columnWidth {
        if grid.width <= columnWidth { content }
        else { ScrollView(.horizontal) { content } }
      } else {
        OverflowScroll { content }
      }
    }.frame(maxWidth: grid.width, alignment: .leading).padding(.vertical, 5)
  }
  private func position(_ lines: [Part], _ j: Int, section: Int, final: Bool,
    marker: String = "") -> ReplyPosition {
    var breaks = j == 0 ? 2 : 1
    while j >= breaks, case .line("") = lines[j - breaks] { breaks += 1 }
    return ReplyPosition(section: section, line: j, breaks: breaks,
      last: final && j == lines.count - 1, marker: marker)
  }
  var body: some View {
    let style = ReadingPreferences.shared.style
    let proseWidth = min(columnWidth ?? style.column, style.column)
    let lineGap = style.lineGap(for: proseWidth)
    let blockGap = style.blockGap
    let parts = streaming ? ReplyMarkdown.sections(text)
      : Self.sectionsMemo.value(text) { ReplyMarkdown.sections(text) }
    VStack(alignment: .leading, spacing: blockGap) {
      ForEach(Array(parts.enumerated()), id: \.offset) { i, s in
        if i % 2 == 1 {
          let end = CodeEnd(last: i == parts.count - 1, streaming: streaming)
          let marker: Character = end == .streaming ? Self.openMarker(in: text, tail: s) : "`"
          CodeBlock(source: s, end: end, marker: marker)
        } else {
          let lines = Self.parse(s)
          VStack(alignment: .leading, spacing: blockGap - 1) {
            ForEach(Array(lines.enumerated()), id: \.offset) { j, part in
              switch part {
              case .formula(let source): equation(source)
              case .table(let rows, let alignments):
                table(rows, alignments)
              case .list(let item):
                HStack(alignment: .top, spacing: 8) {
                  Group {
                    if let done = item.task {
                      Image(systemName: done ? "checkmark.circle.fill" : "circle").foregroundStyle(
                        .tint)
                    } else {
                      Text(item.marker).foregroundStyle(.secondary)
                    }
                  }
                  .frame(minWidth: 15, alignment: .trailing).padding(.top, 1)
                  SelectableRun(value: ReplyTypography.prose(item.text, width: proseWidth - item.inset - 23), project: project,
                    position: position(lines, j, section: i, final: i == parts.count - 1,
                      marker: item.task.map { $0 ? "- [x] " : "- [ ] " } ?? item.marker + " "))
                    .fixedSize(horizontal: false, vertical: true)
                }.padding(.leading, item.inset).padding(.vertical, 2)
              case .quote(let text):
                SelectableRun(value: ReplyTypography.quote(text, width: proseWidth - 38), project: project,
                  position: position(lines, j, section: i, final: i == parts.count - 1))
                  .fixedSize(horizontal: false, vertical: true)
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .padding(.leading, 23).padding(.trailing, 15).padding(.vertical, 12)
                  .background(Color.accentColor.opacity(0.055), in: RoundedRectangle(cornerRadius: 12))
                  .overlay(alignment: .leading) {
                    Capsule().fill(Color.accentColor.opacity(0.68)).frame(width: 3)
                      .padding(.leading, 9).padding(.vertical, 10).allowsHitTesting(false)
                  }
              case .line(let line):
                if let project, let ref = ImageReference.parse(line) {
                  if let url = ref.url(URL(fileURLWithPath: project, isDirectory: true)) {
                    Picture(url: url, alt: ref.alt).id(url)
                  } else {
                    Label(ref.alt + " · 图片不在项目内或地址无效", systemImage: "photo").foregroundStyle(
                      .secondary)
                  }
                } else if ["---", "***", "___"].contains(line) {
                  Divider().padding(.vertical, 5)
                } else if let prefix = ReplyMarkdown.heading(line) {
                  heading(String(line.dropFirst(prefix.count)), size: style.size + (prefix.count == 2 ? 5 : 2),
                    position: position(lines, j, section: i, final: i == parts.count - 1))
                    .padding(.top, j == 0 ? 0 : blockGap)
                } else if line.isEmpty {
                  Color.clear.frame(height: 1)
                } else {
                  let last = i == parts.count - 1 && j == lines.count - 1
                  let live = streaming && last
                  let value = ReplyTypography.prose(line, live: live, width: proseWidth)
                  let animate = live && !reduceMotion && line.utf8.count < 1024
                  StreamLine(run: SelectableRun(value: value, project: project, appending: live,
                    buffer: last ? paragraphBuffer : nil,
                    position: position(lines, j, section: i, final: i == parts.count - 1)),
                    animatableData: Double(value.length))
                    .animation(animate ? .easeOut(duration: 0.15) : nil, value: value.length)
                }
              }
            }
          }
        }
      }
    }.font(Font(style.font())).lineSpacing(lineGap).textSelection(.enabled)
      .environment(\.openURL, ReplyLink.action(project: project) { [$preview] in $preview.wrappedValue = $0 })
      .filePreview($preview, chat: chat)
  }
}

// The sheet may outlive a tab change or an account transition. A selection
// belongs to the original editor, even when the new tab has the same cwd.
@MainActor struct SourceQuote {
  private weak var owner: Chat?
  private let session: String
  private let directory: String

  init(_ chat: Chat) {
    owner = chat
    session = chat.sessionID
    directory = chat.projectDirectory
  }

  func insert(_ selection: SourceExcerpt, from file: URL, into chat: Chat) -> Bool {
    guard owner === chat, chat.acceptsComposerInput,
      SourceText.identical(session, chat.sessionID), SourceText.identical(directory, chat.projectDirectory),
      !selection.text.isEmpty else { return false }
    #if !LEGACY_SESSION_WRITER
      guard !chat.requiresAccountConfirmation else { return false }
    #endif
    let root = URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
    let prefix = root.path == "/" ? "/" : root.path + "/"
    guard file.path.utf8.starts(with: prefix.utf8) else { return false }
    let relative = String(decoding: file.path.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
    let range = selection.firstLine == selection.lastLine
      ? "\(selection.firstLine)" : "\(selection.firstLine)-\(selection.lastLine)"
    let source = Line(kind: .agent, text: "\(relative):\(range)\n\(selection.text)")
    var window = NSApp.keyWindow
    while let parent = window?.sheetParent { window = parent }
    #if !LEGACY_WORKSPACE
      window = chat.workspace?.workspaceWindow ?? window
    #endif
    MessageTools.insertInDraft(source, quoted: true, chat: chat, window: window)
    return true
  }
}

private struct FilePreviewSheet: ViewModifier {
  @Binding var item: ReplyLink.Preview?
  let chat: Chat?
  @State private var quoted = false

  func body(content: Content) -> some View {
    content.sheet(item: $item, onDismiss: {
      guard quoted else { return }
      quoted = false
      if let chat, chat.acceptsComposerInput { chat.workspace?.focusComposer() }
    }) { preview in
      switch preview {
      case .image(let file):
        Picture(url: file, alt: file.lastPathComponent, previewOnly: true)
      case .document(let document):
        DocumentPreview(document: document, chat: chat, onQuote: { quoted = true })
      case .unavailable:
        VStack(spacing: 16) {
          Text("文件不存在或不在当前工作目录内").foregroundStyle(.secondary)
          Button("关闭") { item = nil }.keyboardShortcut(.cancelAction)
        }.padding(32)
      }
    }
  }
}

extension View {
  func filePreview(_ item: Binding<ReplyLink.Preview?>, chat: Chat?) -> some View {
    modifier(FilePreviewSheet(item: item, chat: chat))
  }
}

// Keep a snapshot of the thumbnails the user clicked. A recovered draft
// may prepend other photos while the sheet is open.
struct PhotoSelection: Identifiable {
  let id: UUID
  let items: [Attachment]
  private(set) var index: Int
  var current: Attachment { items[index] }
  var hasPrevious: Bool { index > 0 }
  var hasNext: Bool { index + 1 < items.count }
  init?(_ items: [Attachment], selecting id: UUID) {
    guard let index = items.firstIndex(where: { $0.id == id }) else { return nil }
    self.id = id
    self.items = items
    self.index = index
  }
  mutating func previous() { if hasPrevious { index -= 1 } }
  mutating func next() { if hasNext { index += 1 } }
}

private struct PhotoPreview: View {
  @State var selection: PhotoSelection
  var body: some View {
    let count = selection.items.count
    let title = count == 1 ? "图片预览" : "图片预览  \(selection.index + 1) / \(count)"
    ImagePreview(image: selection.current.image, title: title,
      previous: selection.hasPrevious ? { selection.previous() } : nil,
      next: selection.hasNext ? { selection.next() } : nil,
      copyPhoto: { MessageClipboard.copy([selection.current], to: .general) })
      .id(selection.current.id)
  }
}

struct PhotoStrip: View {
  let items: [Attachment]
  var remove: ((UUID) -> Void)?
  var onDismiss: (() -> Void)?
  @State private var selected: PhotoSelection?
  private var motion = InterfaceMotion()
  private var thumbnails: some View {
    HStack(spacing: 8) {
      ForEach(Array(items.enumerated()), id: \.element.id) { index, photo in
        let position = "第 \(index + 1) 张图片，共 \(items.count) 张"
        Button {
          selected = PhotoSelection(items, selecting: photo.id)
        } label: {
          ChatThumbnail(attachment: photo, fill: remove == nil)
            .frame(width: remove == nil ? 88 : 82, height: remove == nil ? 56 : 62)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
              .strokeBorder(.primary.opacity(0.07)).allowsHitTesting(false))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).help("查看图片").accessibilityLabel("查看" + position)
          .overlay(alignment: .topTrailing) {
            if let remove {
              Button { remove(photo.id) } label: {
                Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                  .foregroundStyle(.white, .black.opacity(0.7))
                  .frame(width: 24, height: 24).contentShape(Rectangle())
              }.buttonStyle(ComposerActionStyle()).help("移除图片").accessibilityLabel("移除" + position)
            }
          }
          .transition(remove == nil || motion.reduced ? .identity : .scale(scale: 0.94).combined(with: .opacity))
      }
    }
  }
  var body: some View {
    Group {
      if remove != nil {
        ScrollView(.horizontal) {
          thumbnails.animation(motion.movement, value: items.count)
        }.frame(height: 64)
      } else {
        ViewThatFits(in: .horizontal) {
          thumbnails.fixedSize()
          ScrollView(.horizontal) { thumbnails }.frame(height: 56).defaultScrollAnchor(.trailing)
        }
      }
    }
    .sheet(item: $selected, onDismiss: onDismiss) { PhotoPreview(selection: $0) }
  }
}
// Keep the tail inside the measured row so it survives native host clipping.
private struct SentShape: Shape {
  let tail: Bool
  var bottomInset: CGFloat { tail ? 6 : 3 }

  func path(in rect: CGRect) -> Path {
    var box = rect
    box.size.height = max(0, rect.height - bottomInset)
    let r = min(17, box.width / 2, box.height / 2)
    guard tail, r > 0 else { return Path(roundedRect: box, cornerRadius: max(0, r)) }
    let x = box.maxX, y = box.maxY
    var path = Path()
    path.move(to: CGPoint(x: box.minX + r, y: box.minY))
    path.addArc(tangent1End: CGPoint(x: x, y: box.minY), tangent2End: CGPoint(x: x, y: y), radius: r)
    path.addLine(to: CGPoint(x: x, y: y - r))
    let scale = min(r / 15, (box.width - r) / 17)
    func point(_ dx: CGFloat, _ dy: CGFloat) -> CGPoint {
      CGPoint(x: x + dx * scale, y: y + dy * r / 15)
    }
    path.addCurve(to: point(-6.5, -2.7), control1: point(0, -9.8), control2: point(-2.4, -5.2))
    path.addCurve(to: point(-6.4, 3.8), control1: point(-8.8, -1.2), control2: point(-8.1, 1.8))
    path.addQuadCurve(to: point(-7.4, 4.8), control: point(-5.2, 5.5))
    path.addCurve(to: point(-17, 0), control1: point(-12, 3.4), control2: point(-13, 0))
    path.addArc(tangent1End: CGPoint(x: box.minX, y: y), tangent2End: box.origin, radius: r)
    path.addArc(tangent1End: box.origin, tangent2End: CGPoint(x: x, y: box.minY), radius: r)
    path.closeSubpath()
    return path
  }
}

struct Bubble: View {
  var tail = true
  let row: Line
  var width: CGFloat?
  var hover: MessageHover?
  @Environment(\.colorSchemeContrast) private var contrast
  var body: some View {
    switch row.kind {
    case .user:
      HStack(spacing: 0) {
        Spacer(minLength: 42)
        VStack(alignment: .trailing, spacing: 8) {
          if !row.photos.isEmpty { PhotoStrip(items: row.photos) }
          if !row.text.isEmpty {
            let style = ReadingPreferences.shared.style
            let shape = SentShape(tail: tail)
            let inset: CGFloat = 12
            let measure = min(580, (width ?? style.column) - 42) - 2 * inset
            SelectableRun(value: ReplyTypography.plain(row.text, style: style,
              width: measure, color: .white), outgoing: true)
              .fixedSize(horizontal: false, vertical: true).clipped()
              .padding(.horizontal, inset).padding(.vertical, 6)
              .padding(.bottom, shape.bottomInset)
              .foregroundStyle(.white)
              .background {
                shape.fill(contrast == .increased
                  ? Color(red: 0.03, green: 0.25, blue: 0.59)
                  : Color(red: 0.16, green: 0.63, blue: 1))
              }
          }
        }
        .padding(.bottom, hover == nil ? 0 : (row.text.isEmpty ? 32 : 26))
        .overlay {
          if let hover {
            MessageActions(hover: hover, target: .user(row.id), alignment: .bottomTrailing) {
              ClipboardButton(title: "复制消息", iconSize: 16) {
                MessageClipboard.copy(row, to: .general)
              }
              .id(row.id)
              .buttonStyle(CopyIconStyle(side: 24))
              .accessibilityIdentifier("user.copy")
            }
          }
        }
        .frame(maxWidth: 580, alignment: .trailing)
      }
    case .agent: RichReply(text: row.text).frame(maxWidth: .infinity, alignment: .leading)
    case .tool:
      DisclosureGroup {
        ScrollView([.horizontal, .vertical]) {
          Text(row.text.isEmpty ? "暂无输出" : row.text).font(.system(size: 12, design: .monospaced))
            .textSelection(.enabled).fixedSize()
        }.hoverScroll().frame(maxWidth: .infinity, maxHeight: 180, alignment: .leading)
      } label: {
        Label(row.label, systemImage: "terminal").font(.callout).foregroundStyle(.secondary)
          .lineLimit(1)
      }
    }
  }
}
extension ReplyState {
  var badge: (String, String, Color) {
    switch self {
    case .idle: return ("", "circle", .secondary)
    case .working: return ("正在回复…", "waveform", .accentColor)
    case .question: return ("等待你回答", "questionmark.bubble", .accentColor)
    case .approval: return ("等待你的确认", "hand.raised.fill", .orange)
    case .stopping: return ("正在停止…", "stop.circle", .secondary)
    case .done: return ("已完成", "checkmark", .secondary)
    case .stopped: return ("已停止", "stop.circle.fill", .secondary)
    case .failed: return ("回复失败", "exclamationmark.circle.fill", .red)
    case .unknown: return ("结果待确认", "questionmark.circle", .orange)
    }
  }
}
struct WaitingDots: View {
  var body: some View {
    Layers().frame(width: 21, height: 5)
      .allowsHitTesting(false).accessibilityHidden(true)
  }

  private struct Layers: NSViewRepresentable {
    @Environment(\.accessibilityReduceMotion) private var reduce

    func makeNSView(context: Context) -> PulseView { PulseView() }
    func updateNSView(_ view: PulseView, context: Context) {
      view.apply(color: Color.secondary.resolve(in: context.environment).cgColor, reduceMotion: reduce)
    }
  }

  final class PulseView: NSView {
    private let dots = (0..<3).map { _ in CALayer() }
    private var changes: AnyCancellable?
    private var reduceMotion = false
    private var animating = false

    init() {
      super.init(frame: .zero)
      wantsLayer = true
      for (index, dot) in dots.enumerated() {
        dot.bounds = CGRect(x: 0, y: 0, width: 5, height: 5)
        dot.position = CGPoint(x: 2.5 + CGFloat(index) * 8, y: 2.5)
        dot.cornerRadius = 2.5
        // The model layer holds the same resting appearance as Reduce Motion.
        dot.opacity = 0.7725
        dot.transform = CATransform3DMakeScale(0.93, 0.93, 1)
        layer?.addSublayer(dot)
      }
      let center = NotificationCenter.default
      changes = center.publisher(for: NSWindow.didChangeOcclusionStateNotification)
        .merge(with: center.publisher(for: .NSProcessInfoPowerStateDidChange))
        .receive(on: DispatchQueue.main)
        .sink { [weak self] note in
          if note.name == .NSProcessInfoPowerStateDidChange || note.object as? NSWindow === self?.window {
            self?.updateAnimation()
          }
        }
    }

    required init?(coder: NSCoder) { nil }

    func apply(color: CGColor, reduceMotion: Bool) {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      for dot in dots where dot.backgroundColor != color { dot.backgroundColor = color }
      CATransaction.commit()
      self.reduceMotion = reduceMotion
      updateAnimation()
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      updateAnimation()
    }
    override func viewDidHide() {
      super.viewDidHide()
      updateAnimation()
    }
    override func viewDidUnhide() {
      super.viewDidUnhide()
      updateAnimation()
    }

    private func updateAnimation() {
      let shouldAnimate = !reduceMotion && !isHiddenOrHasHiddenAncestor
        && window?.occlusionState.contains(.visible) == true && !ProcessInfo.processInfo.isLowPowerModeEnabled
      guard shouldAnimate != animating else { return }
      animating = shouldAnimate
      // Core Animation interpolates the same sine wave without a SwiftUI tick.
      let period = 2 * Double.pi
      for (index, dot) in dots.enumerated() {
        guard shouldAnimate else {
          dot.removeAnimation(forKey: "pulse")
          continue
        }
        let pulses = (0...24).map { 0.5 + 0.5 * sin(period * Double($0) / 24 - Double(index) * 0.95) }
        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = pulses.map { 0.35 + $0 * 0.65 }
        opacity.duration = period / 5.4
        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = pulses.map { 0.8 + $0 * 0.2 }
        scale.duration = opacity.duration
        let pulse = CAAnimationGroup()
        pulse.animations = [opacity, scale]
        pulse.duration = opacity.duration
        pulse.repeatCount = .infinity
        dot.add(pulse, forKey: "pulse")
      }
    }
  }
}
struct ReplyBadge: View {
  let state: ReplyState
  var body: some View {
    let (title, icon, color) = state.badge
    HStack(spacing: 5) {
      if state == .working {
        WaitingDots()
      } else if state == .stopping {
        ProgressView().controlSize(.mini)
      } else {
        Image(systemName: icon).foregroundStyle(color)
      }
      Text(title).foregroundStyle(.secondary)
    }.font(.callout.weight(.medium)).fixedSize().accessibilityElement(children: .combine)
  }
}
struct RunGroup: Identifiable {
  var rows: [Line]
  var live = false
  var userIndex: Int? = nil
  // The retry action resolves the current question on demand. Carry only
  // its ID through every subsequent group, never its body or attachments.
  var questionID: String? = nil
  var id: String { rows[0].id }
  static func group(_ source: some Sequence<Line>, pending: Outgoing? = nil,
    currentPrompt: String? = nil) -> [Self] {
    var groups = [Self]()
    var users = 0
    var questionID: String?
    for item in source {
      if item.kind == .user { questionID = item.id }
      if item.kind == .tool, let previous = groups.last?.rows.first, previous.kind == .tool,
        previous.activityKind == item.activityKind, previous.activityTurn == item.activityTurn
      {
        groups[groups.count - 1].rows.append(item)
      } else {
        groups.append(
          Self(rows: [item], userIndex: item.kind == .user ? users : nil, questionID: questionID))
        if item.kind == .user { users += 1 }
      }
    }
    if let pending {
      // A page may arrive during thread/resume. Only rebase the preview
      // that still belongs to this send, and never add a committed row twice.
      if let currentPrompt {
        guard SourceText.identical(currentPrompt, pending.row.id),
          !groups.contains(where: { $0.userIndex != nil && $0.id == currentPrompt }) else { return groups }
      } else if users != pending.index { return groups }
      groups.append(Self(rows: [pending.row], userIndex: users))
    }
    return groups
  }
}
extension Line {
  // Codex item IDs are scoped by turn. Local pending prompts and ACP
  // chunks have standalone IDs until (or unless) the server assigns one.
  func canRetry(_ questionID: String, pending: String) -> Bool {
    guard kind == .agent, !questionID.isEmpty else { return false }
    guard let turn = activityTurn else { return !questionID.contains("/") }
    guard !turn.isEmpty else { return false }
    guard let slash = questionID.firstIndex(of: "/") else { return questionID == pending }
    return questionID[..<slash] == turn
  }

  // A mounted slice or an open menu may outlive either item. Resolve only
  // when clicked, and require the current nearest user to still be its owner.
  func retryQuestion(_ questionID: String, in lines: [Line], pending: String) -> Line? {
    guard canRetry(questionID, pending: pending),
      let i = lines.lastIndex(where: { $0.id == id }), lines[i].kind == .agent,
      let source = lines[..<i].last(where: { $0.kind == .user }), source.id == questionID
    else { return nil }
    return source
  }
}
struct Outgoing {
  let index: Int
  let row: Line
}
struct OutgoingBubble: View {
  let tail: Bool
  let row: Line
  let arriving: Bool
  var width: CGFloat?
  let hover: MessageHover
  private var motion = InterfaceMotion()
  @State private var landed = false
  var body: some View {
    let moving = arriving && !landed && !motion.reduced
    Bubble(tail: tail, row: row, width: width, hover: hover)
      // Scaling about the tail moves the first line of a tall message by
      // a fraction of its entire height. Keep text and photos at native size.
      .offset(y: moving ? 10 : 0)
      .opacity(moving ? 0.64 : 1)
      .onAppear {
        guard arriving, !landed else { return }
        withAnimation(motion.movement) { landed = true }
      }
  }
}
@MainActor struct MessageTools: ViewModifier {
  let row: Line
  let questionID: String?
  let chat: Chat

  static func insertInDraft(_ source: Line, quoted: Bool, chat: Chat, window: NSWindow? = nil) {
    guard chat.acceptsComposerInput else { return }
    func editor(in node: NSView?) -> MessageView? {
      guard let node, !node.isHidden else { return nil }
      if let view = node as? MessageView, view.chat === chat { return view }
      for child in node.subviews { if let result = editor(in: child) { return result } }
      return nil
    }
    let input = editor(in: window?.contentView)
    input?.finishComposition()
    var addition = ""
    if !source.text.isEmpty {
      let body = quoted
        ? source.text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
          .map { "> " + $0 }.joined(separator: "\n") + "\n\n"
        : source.text
      let breaks = chat.draft.reversed().prefix(2).prefix(while: \.isNewline).count
      addition = String(repeating: "\n", count: chat.draft.isEmpty ? 0 : 2 - breaks) + body
    }
    // An image can occur more than once. Its new ID survives undo/redo.
    let photos = source.photos.map { Attachment(data: $0.data) }
    if let input {
      input.appendToDraft(addition, photos: photos, in: chat)
    } else {
      if !addition.isEmpty { chat.draft += addition }
      if !photos.isEmpty { chat.photos.append(contentsOf: photos) }
    }
    DispatchQueue.main.async { [weak input, weak chat] in
      guard let input, let chat, chat.acceptsComposerInput, input.chat === chat, !input.isHiddenOrHasHiddenAncestor,
        let window = input.window, window.isKeyWindow, MessageView.automaticFocusAllowed(in: window),
        window.makeFirstResponder(input) else { return }
      let end = NSRange(location: input.string.utf16.count, length: 0)
      input.setSelectedRange(end)
      input.scrollRangeToVisible(end)
    }
  }
  private func insert(_ source: Line, quoted: Bool) {
    Self.insertInDraft(source, quoted: quoted, chat: chat, window: NSApp.keyWindow)
  }
  // A menu can outlive an append, including one that freezes its slice.
  // Resolve on click, taking the first ID just as the timeline does.
  // Pending user messages can still be outside the transcript.
  private var current: Line? {
    guard row.kind == .agent else { return row }
    // Scan just IDs without copying each command, attachment and reply.
    let lines = chat.lines, id = row.id
    for i in lines.indices where lines[i].id == id {
      let line = lines[i]
      guard line.kind == .agent, SourceText.identical(line.id, id) else { return nil }
      return line
    }
    return nil
  }
  func copy(to board: NSPasteboard) -> Bool {
    guard let current else { return false }
    return MessageClipboard.copy(current, to: board)
  }
  private var copyButton: some View {
    ClipboardButton(title: "复制消息") { copy(to: .general) }
      .id(row.id)
  }
  @ViewBuilder private var buttons: some View {
    copyButton
    Button {
      guard let current else { NSSound.beep(); return }
      insert(current, quoted: true)
    } label: {
      Label("引用到草稿", systemImage: "quote.opening")
    }
    .help("引用到草稿").accessibilityLabel("引用到草稿")
    #if !LEGACY_SUGGESTIONS
      if !row.suggestions.isEmpty {
        Menu("选择回答并加入草稿") {
          ForEach(Array(row.suggestions.enumerated()), id: \.offset) { _, choice in
            Button {
              guard let answer = row.draftReply(choice, current: current) else { NSSound.beep(); return }
              insert(Line(kind: .user, text: answer), quoted: false)
            } label: {
              Text(verbatim: choice.question + " · " + choice.answer)
            }
          }
        }
      }
    #endif
    if let questionID, row.canRetry(questionID, pending: chat.promptID) {
      Button {
        guard let source = row.retryQuestion(questionID, in: chat.lines, pending: chat.promptID)
        else { return }
        insert(source, quoted: false)
      } label: {
        Label("编辑原问题再试", systemImage: "arrow.clockwise")
      }
      .help("重试 · 将原问题放回输入框，确认后发送").accessibilityLabel("重试，先编辑")
    }
  }
  func body(content: Content) -> some View {
    content
      .contentShape(Rectangle())
      .contextMenu { buttons }
  }
}
#if LEGACY_SUPPLEMENT
// Hot-reloaded UI can still be hosted by a core predating tracked supplements.
extension Chat {
  var hasDraft: Bool { !draft.isEmpty || !photos.isEmpty }
  var canSupplement: Bool {
    codex && running && !stopping && !ended && ready && !Timeline.memory(id).steering && !activeTurn.isEmpty
      && !sessionID.isEmpty && photos.isEmpty && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  func supplement() {
    let memory = Timeline.memory(id)
    guard canSupplement, !memory.steering else { return }
    let turn = activeTurn, thread = sessionID, source = rpc, text = draft
    memory.steering = true
    draft = ""
    Task {
      defer { memory.steering = false; objectWillChange.send() }
      do {
        guard running, !stopping, turn == activeTurn, thread == sessionID, rpc === source
        else { throw Issue("本轮已结束") }
        let response = try await source.call("turn/steer", [
          "threadId": thread, "expectedTurnId": turn, "input": payload(text, []),
        ], timeout: 15)
        guard response.str("turnId") == turn else { throw Issue("回合不匹配") }
      } catch {
        guard !ended else { return }
        draft = [text, draft].filter { !$0.isEmpty }.joined(separator: "\n")
        self.error = "未能确认补充消息，已保留草稿。 " + error.localizedDescription
      }
    }
  }
}
#endif

// A cached page or a replaced card can still deliver one final action
// before the next layout pass. Only the visible request can take input.
extension Chat {
  func presentsRequest(_ request: Consent) -> Bool {
    acceptsComposerInput && running && !stopping && requests.first?.id == request.id
  }
}

#if !LEGACY_QUESTIONS
private struct QuestionCard: View {
  let chat: Chat
  let request: Consent
  @ObservedObject var form: QuestionForm

  private func text(for id: String) -> Binding<String> {
    Binding {
      if case .text(let value) = form.answers[id] { return value }
      return ""
    } set: { value in
      guard chat.presentsRequest(request) else { return }
      // A field editor can echo the programmatic clear after an option tap.
      if value.isEmpty, case .option = form.answers[id] { return }
      form.answers[id] = .text(value)
    }
  }

  @ViewBuilder private func editor(_ question: QuestionForm.Question) -> some View {
    if !question.header.isEmpty {
      Text(verbatim: question.header).font(.caption.bold()).foregroundStyle(.secondary)
    }
    Text(verbatim: question.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    ForEach(question.options) { option in
      let selected = form.answers[question.id] == .option(option.id)
      Button {
        guard chat.presentsRequest(request) else { return }
        form.answers[question.id] = .option(option.id)
      } label: {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
          Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
          VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: option.id).fontWeight(.medium)
            if !option.detail.isEmpty {
              Text(verbatim: option.detail).font(.callout).foregroundStyle(.secondary)
            }
          }.fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
      }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
    if question.acceptsText {
      if question.secret {
        SecureField("输入回答", text: text(for: question.id))
          .accessibilityLabel(question.text)
          .accessibilityHint("提交后，Codex 可能将回答保存在本机会话记录中。")
      } else {
        TextField(question.options.isEmpty ? "输入回答" : "其他回答",
          text: text(for: question.id), axis: .vertical)
          .lineLimit(1...4).accessibilityLabel(question.text)
      }
    }
  }

  var body: some View {
    #if LEGACY_QUESTION_PROGRESS
      let incomplete = form.result == nil
    #else
      let remaining = form.unanswered
      let incomplete = !form.active || !remaining.isEmpty
    #endif
    ScrollViewReader { proxy in
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Label(form.blocking ? "等待你回答" : "Codex 提问，请回答或跳过", systemImage: "questionmark.bubble")
            .font(.headline)
          #if !LEGACY_QUESTION_PROGRESS
            if form.questions.count > 1 {
              Spacer()
              Text("已答 \(form.questions.count - remaining.count)/\(form.questions.count)")
                .font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
          #endif
        }
        ScrollView {
          VStack(alignment: .leading, spacing: 8) {
            ForEach(form.questions) { question in
              if question.id != form.questions.first?.id { Divider() }
              VStack(alignment: .leading, spacing: 8) {
                editor(question)
              }.id(question.id)
            }
          }.frame(maxWidth: .infinity, alignment: .leading)
        }.hoverScroll().frame(maxHeight: 170)
        if form.questions.contains(where: { $0.secret && $0.acceptsText }) {
          Label("提交后，Codex 会收到回答，并可能将它保存在本机会话记录中。", systemImage: "lock")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        HStack {
          #if !LEGACY_QUESTION_PROGRESS
            if form.questions.count > 1, let question = remaining.first {
              Button("定位未答题") { proxy.scrollTo(question.id, anchor: .top) }
                .buttonStyle(.link).help("跳到第一个未回答的问题")
            }
          #endif
          Spacer()
          Button("跳过") {
            if chat.presentsRequest(request) { chat.respond(request, allow: false) }
          }.help(form.questions.count > 1 ? "跳过这组问题，不提交任何回答" : "跳过这个问题")
          Button("提交回答") {
            if chat.presentsRequest(request) { chat.answer(request) }
          }.buttonStyle(.borderedProminent).disabled(incomplete)
        }
      }.padding(12).background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
    }
  }
}
#endif

// Keep the same NSTextView (including IME and undo state) across line wraps.
// Measure against the compact width first so moving the controls never causes
// a draft to alternate between the two layouts.
private struct ComposerLayout: Layout {
  let hasLineBreak: Bool

  private func frames(width: CGFloat, views: Subviews) -> (add: CGRect, editor: CGRect, actions: CGRect) {
    let add = views[0].sizeThatFits(.unspecified)
    var actions = views[2].sizeThatFits(.unspecified)
    actions.width = min(actions.width, max(0, width - add.width - 8))
    let row = max(add.height, actions.height)
    let leading = add.width + 6
    let inline = width - leading - 8 - actions.width
    if !hasLineBreak, inline >= 240 {
      let editor = views[1].sizeThatFits(.init(width: inline, height: nil))
      if editor.height <= row {
        return (CGRect(x: 0, y: (row - add.height) / 2, width: add.width, height: add.height),
          CGRect(x: leading, y: (row - editor.height) / 2, width: inline, height: editor.height),
          CGRect(x: width - actions.width, y: (row - actions.height) / 2, width: actions.width, height: actions.height))
      }
    }
    let editor = views[1].sizeThatFits(.init(width: width, height: nil))
    let y = editor.height + 10
    return (CGRect(x: 0, y: y + (row - add.height) / 2, width: add.width, height: add.height),
      CGRect(x: 0, y: 5, width: width, height: editor.height),
      CGRect(x: width - actions.width, y: y + (row - actions.height) / 2, width: actions.width, height: actions.height))
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.width ?? 800
    let items = frames(width: width, views: subviews)
    return CGSize(width: width, height: max(items.add.maxY, items.actions.maxY))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let items = frames(width: bounds.width, views: subviews)
    for (view, frame) in zip(subviews, [items.add, items.editor, items.actions]) {
      view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.midY),
        anchor: .leading, proposal: ProposedViewSize(frame.size))
    }
  }
}

private struct ComposerActionStyle: ButtonStyle {
  private var motion = InterfaceMotion()

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .opacity(configuration.isPressed ? 0.82 : 1)
      .scaleEffect(configuration.isPressed && !motion.reduced ? 0.92 : 1)
      .animation(motion.feedback, value: configuration.isPressed)
  }
}

#if !LEGACY_MESSAGE_QUEUE
private struct QueuedMessages: View {
  @ObservedObject var chat: Chat
  let sender: ComposerSender

  var body: some View {
    if !chat.queuedMessages.isEmpty {
      VStack(alignment: .leading, spacing: 2) {
        if chat.queuePaused {
          Label("排队已暂停，点编辑移回草稿", systemImage: "pause.circle")
            .font(.callout).foregroundStyle(.orange)
        } else if chat.rpc.shared {
          Text(chat.running ? "手机接力中，本轮结束后请手动发送" : "手机接力中，等待你确认发送")
            .font(.callout).foregroundStyle(.secondary)
        }
        ForEach(chat.queuedMessages) { message in
          HStack(spacing: 8) {
            Image(systemName: "clock").foregroundStyle(.secondary).accessibilityLabel("待发送")
            Text(verbatim: String(message.text.prefix(160)))
              .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            if chat.rpc.shared && !chat.running && !chat.queuePaused && chat.queuedMessages.first?.id == message.id {
              if chat.checkingQueue {
                ProgressView().controlSize(.small)
              } else {
                Button("发送") { Task { await chat.confirmQueued(message.id) } }
                  .buttonStyle(.borderless).disabled(!chat.canConfirmQueued)
                  .foregroundStyle(Color.accentColor)
                  .help("确认共享会话空闲后发送这一条").accessibilityLabel("发送排队消息")
              }
            }
            Button { sender.editQueued(message.id, in: chat) } label: {
              Image(systemName: "pencil").frame(width: 24, height: 24).contentShape(Rectangle())
            }.help("移回输入框编辑，保留已有草稿").accessibilityLabel("编辑排队消息")
            Button {
              if chat.acceptsComposerInput { chat.withdrawQueued(message.id) }
            } label: {
              Image(systemName: "xmark").frame(width: 24, height: 24).contentShape(Rectangle())
            }.help("撤回并删除这条排队消息").accessibilityLabel("撤回排队消息")
          }
        }
      }.buttonStyle(.plain).font(.callout).padding(.horizontal, 11).padding(.vertical, 2)
        .modifier(ComposerHint())
    }
  }
}

private struct RunningActions: View {
  @ObservedObject var chat: Chat
  let sender: ComposerSender
  let commandReturn: Bool
  private var queueHelp: String {
    if chat.queuePaused { return "请先处理已暂停的消息" }
    if chat.queuedMessages.count >= Chat.queueLimit { return "最多排队 \(Chat.queueLimit) 条" }
    if !chat.photos.isEmpty { return "只支持排队文字消息" }
    if chat.awaitingSupplement { return "请等待补充消息确认" }
    if chat.rpc.shared { return "手机接力模式下只排队，本轮结束后请手动确认发送" }
    return "本轮成功后按顺序发送，切换会话或停止会暂停排队"
  }
  var body: some View {
    let turn = chat.activeTurn
    let queueTitle = chat.rpc.shared ? "本轮后确认发送" : "本轮结束后发送"
    HStack(spacing: 16) {
      Spacer(minLength: 0)
      Button {
        guard chat.running, chat.activeTurn == turn else { return }
        sender.submit(chat)
      } label: {
        HStack(spacing: 4) {
          Text("补充当前任务")
          Text(commandReturn ? "⌘↩" : "↩").foregroundStyle(.secondary)
        }.foregroundStyle(chat.canSupplement ? Color.accentColor : Color.secondary)
      }.disabled(!chat.canSupplement).help("补充到当前任务，不中断生成")
        .accessibilityLabel("补充当前任务")
      Button {
        sender.enqueue(chat, after: turn)
      } label: {
        Label(queueTitle, systemImage: "clock")
          .foregroundStyle(chat.canQueue ? Color.accentColor : Color.secondary)
      }.disabled(!chat.canQueue).help(queueHelp).accessibilityLabel(queueTitle)
    }.buttonStyle(.borderless).font(.callout.weight(.medium)).lineLimit(1)
      .padding(.horizontal, 6).padding(.bottom, 2)
  }
}
#endif

private struct ComposerSurface: View {
  let sender: ComposerSender
  private var motion = InterfaceMotion()
  @State private var pulse = 0

  var body: some View {
    // Anchor the animated glass to the bottom. The editor, selection and
    // transcript inset get their final geometry in a single layout pass.
    GeometryReader { proxy in
      Color.clear.overlay(alignment: .bottom) {
        ChromeSurface(RoundedRectangle(cornerRadius: 22, style: .continuous))
          .frame(height: proxy.size.height)
          .animation(motion.movement, value: proxy.size.height)
      }
    }
    .keyframeAnimator(initialValue: CGFloat.zero, trigger: pulse) { surface, amount in
      surface.scaleEffect(x: 1 + amount * 0.006, y: 1 + amount * 0.035)
    } keyframes: { _ in
      CubicKeyframe(1, duration: 0.09)
      SpringKeyframe(0, duration: 0.28, spring: .snappy)
    }
    .onReceive(sender.presses) { if !motion.reduced { pulse &+= 1 } }
    .allowsHitTesting(false)
  }
}

private struct ListSyncTimeKey: EnvironmentKey {
  static let defaultValue: Date? = nil
}
extension EnvironmentValues {
  var tandemListSync: Date? {
    get { self[ListSyncTimeKey.self] }
    set { self[ListSyncTimeKey.self] = newValue }
  }
}

// Read just the end of the loaded transcript on demand. No second model
// request, draft mutation, disk cache, or work in the streaming update path.
struct ConversationRecap {
  var question = ""
  var answer = ""
  var commands = 0
  var failed = 0
  var edits = 0
  var clipped = false

  static func excerpt(_ source: String, limit: Int) -> String {
    let bytes = source.utf8.prefix(limit * 4)
    let text = String(String(decoding: bytes, as: UTF8.self).prefix(limit))
    let clipped = text.utf8.count < source.utf8.count
    let clean = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return clean.isEmpty ? "" : clean + (clipped ? "…" : "")
  }

  init(_ lines: [Line], currentTurn: String? = nil) {
    var turn = currentTurn.map { $0[...] }
    var metadata = Line.BrowserCompletion()
    for row in lines.suffix(512).reversed() {
      if row.label == "contextCompaction" { continue }
      if row.kind == .agent, metadata.title(of: row) != nil { continue }
      if let turn, let other = row.activityTurn, !turn.utf8.elementsEqual(other.utf8) { return }
      if turn == nil { turn = row.activityTurn }
      switch row.kind {
      case .user:
        question = Self.excerpt(row.text, limit: 140)
        if question.isEmpty && !row.photos.isEmpty { question = "图片 × \(row.photos.count)" }
        return
      case .agent:
        if answer.isEmpty { answer = Self.excerpt(row.text, limit: 320) }
      case .tool:
        if row.activity?.kind == .shell { commands += 1 }
        if row.activity?.kind == .edit { edits += 1 }
        if row.activity?.state == .failed { failed += 1 }
      }
    }
    clipped = lines.count > 512
  }

  @MainActor static func current(_ chat: Chat) -> Self {
    #if !LEGACY_PROMPT
      if chat.running && chat.codex {
        if let user = chat.pendingUser, chat.activeTurn.isEmpty {
          return Self([user])
        }
        if !chat.activeTurn.isEmpty {
          var excerpt = Self(chat.lines, currentTurn: chat.activeTurn)
          if excerpt.question.isEmpty, let user = chat.pendingUser {
            excerpt.question = Self([user]).question
          }
          return excerpt
        }
      }
    #endif
    return Self(chat.lines)
  }
}

private struct RecapPanel: View {
  @ObservedObject var chat: Chat
  let latest: () -> Void
  @State private var snapshot: ConversationRecap?
  @Environment(\.tandemListSync) private var synced
  @Environment(\.dismiss) private var dismiss

  @ViewBuilder private func section(_ heading: String, _ value: String, lines: Int) -> some View {
    if !value.isEmpty {
      VStack(alignment: .leading, spacing: 4) {
        Text(verbatim: heading).font(.caption.weight(.medium)).foregroundStyle(.secondary)
        Text(verbatim: value).lineLimit(lines).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
          .textSelection(.enabled)
      }
    }
  }

  private var connection: String {
    #if !LEGACY_RUNTIME
      if let label = chat.link.label { return label }
    #endif
    #if !LIVE || !LEGACY_CWD || LIVE_SHARED_CWD
      if chat.rpc.shared {
        return chat.rpc.connected && chat.ready ? "已连接共享服务" : "共享服务未连接"
      }
      if SharedCodexHost.enabled { return "共享服务未连接" }
    #endif
    return chat.rpc.connected ? "独立连接" : "未连接"
  }

  @ViewBuilder private var details: some View {
    let recap = snapshot ?? ConversationRecap.current(chat)
    let state = ReplyState.current(chat)
    HStack {
      Text("会话回顾").font(.headline)
      Spacer()
      if state != .idle { ReplyBadge(state: state) }
    }
    if chat.codex {
      HStack(spacing: 5) {
        Image(systemName: "desktopcomputer")
        Text(verbatim: connection)
        Spacer()
        if let synced {
          Text("列表同步 \(synced.formatted(ReplyFooter.clock))")
            .monospacedDigit().help(synced.formatted(date: .long, time: .standard))
        }
      }.font(.caption).foregroundStyle(.secondary)
        .help("此处显示本机与 Codex 服务的连接状态，无法判断 iPhone 是否在线。")
    }
    if !recap.question.isEmpty || !recap.answer.isEmpty {
      Divider()
      section("最近提问", recap.question, lines: 3)
      section("最近回复", recap.answer, lines: 6)
    }
    #if !LEGACY_TURN_PLAN
      if let plan = chat.turnPlan, let step = plan.steps.first(where: { $0.status == .inProgress })
        ?? plan.steps.first(where: { $0.status == .pending }) {
        section("任务计划 · \(plan.completed)/\(plan.steps.count)", step.text, lines: 2)
      }
    #endif
    if recap.commands + recap.edits + recap.failed > 0 {
      HStack(spacing: 12) {
        if recap.commands > 0 { Label("\(recap.commands) 条命令", systemImage: "terminal") }
        if recap.edits > 0 { Label("\(recap.edits) 次编辑", systemImage: "pencil") }
        if recap.failed > 0 { Text("\(recap.failed) 次失败").foregroundStyle(.orange) }
      }.foregroundStyle(.secondary).font(.callout)
    }
    Divider()
    HStack {
      Text(recap.clipped ? "最近 512 条记录的摘录" : "本机摘录").font(.caption).foregroundStyle(.secondary)
      Spacer()
      Button("回到最新消息") { dismiss(); latest() }
        .accessibilityIdentifier("recap.latest")
    }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      #if !LEGACY_SESSION_WRITER
        if chat.requiresAccountConfirmation { Text("请先确认会话所属账号。") }
        else { details }
      #else
        details
      #endif
    }.padding(18).frame(width: 352, alignment: .leading)
      #if !LEGACY_TRANSCRIPT && !LEGACY_COMMAND_OUTPUT
        // Only the presented popover observes transcript activity. Do not
        // hold the backing array or rescan it for every text fragment.
        .onReceive(chat.transcript.$value.merge(with: chat.commandOutput.$value)
          .throttle(for: .milliseconds(400), scheduler: RunLoop.main, latest: true)) { _ in
            snapshot = ConversationRecap.current(chat)
          }
        .onChange(of: chat.running) { _, _ in snapshot = nil }
      #endif
  }
}

struct Conversation: View {
  @ObservedObject private var reading = ReadingPreferences.shared
  static let findSpace: CGFloat = 88
  #if LEGACY_INSPECTOR
    @State private var legacyInspector: InspectorTab?
    private var panel: Binding<InspectorTab?> { $legacyInspector }
  #else
    private var panel: Binding<InspectorTab?> { $chat.inspector }
  #endif
  @State private var available: CGFloat = 0
  private var inspectorWidth: CGFloat { min(490, max(340, available * 0.37)) }
  @ObservedObject var chat: Chat
  let collapsed: Bool
  let meter: Meter
  var finding = false
  var notices: ReplyNotices? = nil
  @AppStorage("Tandem.commandReturn") private var commandReturn = false
  private func addImage() {
    guard chat.acceptsComposerInput else { return }
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.image]
    panel.allowsMultipleSelection = true
    defer { sender.resumeTyping(in: chat) }
    guard panel.runModal() == .OK, chat.acceptsComposerInput else { return }
    ComposerImages.files(panel.urls).add(to: chat, via: sender.boundEditor(for: chat))
  }
  @State var follow = true
  @State private var returnControl = ReturnControl()
  @State private var sender = ComposerSender()
  private var motion = InterfaceMotion()
  @State private var outgoing: Outgoing?
  @State private var arrivingIndex: Int?
  private func sendMessage() {
    guard chat.acceptsComposerInput else { return }
    if chat.running {
      chat.supplement()
      return
    }
    guard chat.canSend else { return }
    let index = chat.lines.lazy.filter { $0.kind == .user }.count
    #if LEGACY_PROMPT
      let row = Line(kind: .user, text: chat.draft.trimmingCharacters(in: .whitespacesAndNewlines),
        photos: chat.photos)
    #endif
    ProjectMode.submit(chat)
    guard chat.running else { return }
    #if !LEGACY_PROMPT
      // Share the real local identity until the server assigns an item ID.
      guard let row = chat.pendingUser else { return }
    #endif
    let preview = Outgoing(index: index, row: row)
    follow = true
    jump &+= 1
    outgoing = preview
    arrivingIndex = preview.index
  }
  @State private var jump = 0
  #if LEGACY_CORE
    @State private var legacyResult: ReplyState = .idle
    @State private var seenRunning = false
    private func legacyStatus() async {
      if chat.running {
        seenRunning = true
        legacyResult = .idle
        return
      }
      guard chat.ready, !chat.lines.isEmpty else { return }
      if chat.codex {
        let last = try? await chat.rpc.call(
          "thread/turns/list",
          [
            "threadId": chat.sessionID, "sortDirection": "desc", "itemsView": "notLoaded",
            "limit": 1,
          ], timeout: 5)
        guard !Task.isCancelled, !chat.running else { return }
        legacyResult = ReplyState.result(last?.rows("data").first?.str("status") ?? "")
      } else if seenRunning {
        legacyResult = chat.error.isEmpty ? .done : .failed
      }
    }
  #endif
  private var phase: ReplyState {
    #if LEGACY_CORE
      ReplyState.current(chat, fallback: legacyResult)
    #else
      ReplyState.current(chat)
    #endif
  }
  @State private var footerHeight: CGFloat = 86
  @State private var branch = ""
  @State private var branchDirectory = ""
  @State private var recapOpen = false
  private struct BranchRequest: Equatable {
    let path: String
    let running: Bool
  }
  private var header: some View {
    let directory = chat.projectDirectory
    return HStack(spacing: 9) {
      VStack(alignment: .leading, spacing: 2) {
        Text(chat.title).font(.system(size: 14, weight: .bold)).lineLimit(1)
        HStack(spacing: 5) {
          Image(systemName: branch.isEmpty ? "folder" : "arrow.triangle.branch")
            .font(.system(size: 10))
          let folder = directory == NSHomeDirectory() ? "~" : URL(fileURLWithPath: directory).lastPathComponent
          Text(verbatim: branch.isEmpty ? folder : folder + " · " + branch)
            .font(.system(size: 11, design: .monospaced))
        }.foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
      }.contentShape(Rectangle())
        .help("\(chat.title)\n\(directory)")
        .task(id: BranchRequest(path: directory, running: chat.running)) {
          if branchDirectory != directory {
            branchDirectory = directory
            branch = ""
          } else if chat.running && !branch.isEmpty { return }
          let root = URL(fileURLWithPath: directory, isDirectory: true)
          let result = await Task.detached(priority: .utility) {
            (try? ProjectReader.git(root, ["branch", "--show-current"]))?
              .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
          }.value
          if !Task.isCancelled { branch = result }
        }
      Spacer(minLength: 1)
      #if !LEGACY_RUNTIME
        if let label = chat.link.label {
          if chat.link == .stale {
            Button {
              chat.reconcile(force: true)
            } label: {
              Label("重新同步", systemImage: "arrow.clockwise")
            }.help("上次同步未完成，点击重新读取会话").disabled(chat.running)
          } else {
            Label(
              label,
              systemImage: chat.link == .offline ? "bolt.slash" : "arrow.triangle.2.circlepath"
            )
            .font(.caption).foregroundStyle(.secondary).fixedSize()
          }
        }
      #endif
      if !chat.lines.isEmpty && !chat.ready && chat.error.isEmpty {
        ProgressView().controlSize(.small)
      }
      if phase != .idle && phase != .done && available > 820 {
        WhileReadingHistory(follow: $follow) { ReplyBadge(state: phase) }
      }
      if !chat.lines.isEmpty {
        Button { recapOpen.toggle() } label: {
          Image(systemName: "clock.arrow.circlepath").font(.system(size: 14, weight: .medium))
            .frame(width: 30, height: 30).contentShape(Circle())
        }.buttonStyle(.plain).foregroundStyle(.secondary)
          .background { ChromeSurface(Circle(), interactive: true) }
          .accessibilityLabel("会话回顾").accessibilityIdentifier("conversation.recap")
          .help("会话回顾与连接状态")
          .popover(isPresented: $recapOpen, arrowEdge: .bottom) {
            RecapPanel(chat: chat) {
              #if !LEGACY_SHARED_ARRIVAL
                chat.clearSharedArrival()
              #endif
              follow = true
              jump &+= 1
            }
          }
          .onDisappear { recapOpen = false }
      }
      InspectorButtons(selection: panel)
    }.frame(height: 52).padding(.leading, collapsed ? 140 : 16).padding(.trailing, 16)
  }
  private var placeholder: String {
    #if !LEGACY_SUPPLEMENT
      if chat.awaitingSupplement { return "正在确认补充消息…" }
    #endif
    #if !LIVE || !LEGACY_COMPACTION
      if chat.automaticCompaction { return "正在压缩上下文，可继续输入…" }
    #endif
    return chat.running && chat.codex ? "补充当前任务…" : "输入任务…"
  }
  private func approvalCard(_ ask: Consent) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(ask.title).bold()
      ScrollView {
        Text(ask.detail).font(.system(.callout, design: .monospaced)).textSelection(
          .enabled
        )
        .frame(maxWidth: .infinity, alignment: .leading)
      }.hoverScroll().frame(maxHeight: 96)
      HStack {
        Spacer()
        Button("拒绝") {
          if chat.presentsRequest(ask) { chat.respond(ask, allow: false) }
        }
        if ask.yes != nil {
          Button("允许本次") {
            if chat.presentsRequest(ask) { chat.respond(ask, allow: true) }
          }
        }
      }
    }.padding(12).background(
      Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
  }
  #if !LEGACY_CORE && !LEGACY_HISTORY_RESTORE
    @ViewBuilder private var reconnectControl: some View {
      if chat.needsHistoryRestore {
        Button("恢复历史") { Task { await chat.restoreHistory() } }
          .help("以只读模式重新载入本机会话，不发送消息")
      } else {
        Button("重新连接") { chat.retryReading() }.disabled(chat.loadingOlder)
      }
    }
  #endif

  private var composer: some View {
    VStack(spacing: 8) {
      #if !LEGACY_IMAGE_IMPORT_QUEUE
        if chat.importingImages {
          HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text("正在添加图片…")
            Spacer()
            Button("取消") { if chat.acceptsComposerInput { chat.cancelImageImports() } }.accessibilityLabel("取消添加图片")
          }.font(.callout).modifier(ComposerHint())
        }
      #endif
      #if !LEGACY_IMAGE_IMPORT_NOTICE
        if !chat.imageImportError.isEmpty {
          HStack(spacing: 6) {
            Label(chat.imageImportError, systemImage: "photo.badge.exclamationmark")
              .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            Button { chat.imageImportError = "" } label: {
              Image(systemName: "xmark").frame(width: 22, height: 22).contentShape(Rectangle())
            }.buttonStyle(.plain).help("关闭图片提示").accessibilityLabel("关闭图片提示")
          }.font(.callout).foregroundStyle(.orange).modifier(ComposerHint())
        }
      #endif
      #if !LEGACY_SUPPLEMENT
        if !chat.supplementNotice.isEmpty {
          Label(chat.supplementNotice, systemImage: "exclamationmark.triangle")
            .font(.callout).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading).modifier(ComposerHint())
        }
      #endif
      if chat.codex && chat.running && !chat.photos.isEmpty {
        #if LEGACY_SUPPLEMENT_IMAGES
          Text("当前窗口仍在使用旧核心。任务结束后退出并重新打开 Tandem，即可在生成中补充图片。")
            .font(.callout).foregroundStyle(.secondary).modifier(ComposerHint())
        #else
          if chat.choice?.acceptsImages == false {
            Text("当前模型不支持图片。可移除图片补充文字，或等本轮结束后切换模型。")
              .font(.callout).foregroundStyle(.orange).modifier(ComposerHint())
          }
        #endif
      }
      if !chat.error.isEmpty || chat.requests.first != nil {
        VStack(spacing: 5) {
          if !chat.error.isEmpty {
            HStack {
              ScrollView {
                Text(chat.error).foregroundStyle(.orange).textSelection(.enabled).frame(
                  maxWidth: .infinity, alignment: .leading)
              }.hoverScroll().frame(maxHeight: 55)
              #if !LEGACY_CORE
                if chat.codex && !chat.ready && !chat.running {
                  #if LEGACY_HISTORY_RESTORE
                    Button("重新连接") { chat.retryReading() }.disabled(chat.loadingOlder)
                  #else
                    #if LEGACY_SESSION_WRITER
                      reconnectControl
                    #else
                      if chat.requiresAccountConfirmation {
                        if chat.isLocalFirstDraft {
                          Button("用当前账号继续") { Task { await chat.continueFirstDraft() } }
                            .disabled(chat.changingConnection)
                            .help("保留草稿和附件，不会自动发送")
                        }
                      } else {
                        reconnectControl
                      }
                    #endif
                  #endif
                }
              #endif
            }
          }
          if let ask = chat.requests.first {
            #if LEGACY_QUESTIONS
              approvalCard(ask)
            #else
              if let form = ask.form {
                QuestionCard(chat: chat, request: ask, form: form).id(ask.id)
              } else {
                approvalCard(ask)
              }
            #endif
          }
        }.padding(10).chrome(16)
      }
      #if !LEGACY_MESSAGE_QUEUE
        QueuedMessages(chat: chat, sender: sender)
      #endif
      VStack(spacing: 8) {
        if !chat.photos.isEmpty {
          PhotoStrip(items: chat.photos, remove: { id in
            if chat.acceptsComposerInput { sender.removePhoto(id, in: chat) }
          }, onDismiss: { sender.resumeTyping(in: chat) })
          .transition(motion.reveal)
        }
        ComposerLayout(hasLineBreak: chat.draft.utf8.contains(10)) {
          Button(action: addImage) {
            Image(systemName: "plus").font(.system(size: 17, weight: .medium)).frame(
              width: 25, height: 30
            ).contentShape(Rectangle())
          }.buttonStyle(ComposerActionStyle()).foregroundStyle(Color(nsColor: .secondaryLabelColor)).help(
            "添加图片，也可拖到输入框或按 ⌘V 粘贴").accessibilityLabel("添加图片")
          Composer(chat: chat, draft: chat.draft, firstPhoto: chat.photos.first?.id,
            commandReturn: commandReturn, sender: sender, send: sendMessage)
            .frame(minWidth: 82, maxWidth: .infinity).overlay(alignment: .leading) {
              if chat.draft.isEmpty {
                Text(placeholder).font(Font(reading.style.font())).lineLimit(1).foregroundStyle(
                  Color(nsColor: .placeholderTextColor)
                )
                .padding(.leading, 5).allowsHitTesting(false).accessibilityHidden(true)
              }
            }
          HStack(spacing: 5) {
            ChatControls(chat: chat) { sender.resumeTyping(in: chat) }
            ModelControl(chat: chat) { sender.resumeTyping(in: chat) }
            if chat.running {
              #if LEGACY_MESSAGE_QUEUE
              if chat.codex && !chat.draft.isEmpty {
                Button { sender.submit(chat) } label: {
                  Image(systemName: "arrow.up.circle.fill").font(.system(size: 27))
                }.buttonStyle(ComposerActionStyle()).foregroundStyle(Color.accentColor)
                  .disabled(!chat.canSupplement)
                  .help("补充到当前任务，不中断生成").accessibilityLabel("补充到当前任务")
              }
              #endif
              Button {
                if chat.acceptsComposerInput { chat.stop() }
              } label: {
                Image(systemName: "stop.circle.fill").font(.system(size: 27))
              }.buttonStyle(ComposerActionStyle()).disabled(chat.stopping).help("停止生成").accessibilityLabel("停止生成")
            } else {
              let canSend = chat.canSend
              Button { if !chat.running { sender.submit(chat) } } label: {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 27))
              }.buttonStyle(ComposerActionStyle()).foregroundStyle(
                canSend ? Color.accentColor : Color.secondary.opacity(0.5)
              ).disabled(!canSend)
                .animation(motion.feedback, value: canSend)
                .help(commandReturn ? "发送  ⌘↩  ·  换行  ↩" : "发送  ↩  ·  换行  ⇧↩ 或 ⌥↩")
                .accessibilityLabel("发送")
            }
          }.animation(motion.movement, value: chat.running)
        }
        #if !LEGACY_MESSAGE_QUEUE
          if chat.codex && chat.running && !chat.automaticCompaction && !SlashCommands.matches(chat.draft)
            && (!chat.draft.isEmpty || !chat.photos.isEmpty) {
            RunningActions(chat: chat, sender: sender, commandReturn: commandReturn)
          }
        #endif
      }.padding(.leading, 12).padding(.trailing, 9).padding(.vertical, 7)
        .background { ComposerSurface(sender: sender) }
        .overlay(alignment: .topLeading) {
          SlashPanel(chat: chat, commands: sender.commands, sender: sender)
            .alignmentGuide(.top) { $0[.bottom] + 8 }
        }
      UsageStrip(chat: chat, meter: meter)
    }.frame(maxWidth: reading.style.column).padding(.horizontal, 24).padding(.bottom, 13)
  }
  private var promptPreview: Outgoing? {
    guard chat.running, chat.promptID.isEmpty, chat.activeTurn.isEmpty else { return nil }
    #if !LEGACY_PROMPT
      // A queued prompt can start before SwiftUI sees an idle frame.
      guard chat.pendingUser?.id == outgoing?.row.id else { return nil }
    #endif
    return outgoing
  }
  private var feed: some View {
    Timeline(
      // The local user row replaces the preview before turn/start. A server echo
      // can clear promptID in that same frame, by which point activeTurn is set.
      chat: chat, pending: promptPreview,
      arriving: arrivingIndex,
      phase: phase, jump: jump, footer: footerHeight, follow: $follow, returnControl: returnControl
    )
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .overlay {
      if chat.lines.isEmpty && outgoing == nil && !chat.running { HistoryPlaceholder(chat: chat) }
    }
    #if LEGACY_CORE
      .task(id: [chat.ready, chat.running]) { await legacyStatus() }
    #endif
    .task(id: outgoing?.row.id) {
      guard outgoing != nil else { return }
      try? await Task.sleep(for: .milliseconds(420))
      if !Task.isCancelled { arrivingIndex = nil }
    }
    .onChange(of: chat.running) { _, running in
      if !running {
        outgoing = nil
        arrivingIndex = nil
      }
    }
    .overlay(alignment: .bottom) {
      JumpToBottom(follow: $follow, control: returnControl, chat: chat, notices: notices)
        .padding(.bottom, footerHeight + 10)
    }
    .overlay(alignment: .bottom) {
      composer.frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) {
          ceil($0.size.height)
        } action: { h in
          if h > 0 { footerHeight = h }
        }
        .background {
          ComposerBackdrop().allowsHitTesting(false)
        }
    }
  }
  var body: some View {
    let inspector = panel.wrappedValue
    feed
      // Keep the first message reachable even when the scroller is at
      // zero. The feed already reserves the title bar's height.
      .padding(.top, finding ? Self.findSpace : 0)
      .padding(.trailing, inspector != nil && available > 920 ? inspectorWidth + 10 : 0)
      .onChange(of: finding) { _, active in
        if active && available <= 920 { panel.wrappedValue = nil }
      }
      .overlay(alignment: .trailing) {
        if inspector != nil {
          InspectorPane(chat: chat, selection: panel, coversMessages: available <= 920)
            .frame(width: inspectorWidth).padding(.trailing, 10).padding(.bottom, 10).padding(
              .top, 53 + (finding ? Self.findSpace : 0)
            )
            .transition(.move(edge: .trailing).combined(with: .opacity))
        }
      }
      .animation(motion.movement, value: inspector)
      .overlay(alignment: .top) {
        Rectangle().fill(Color(nsColor: .textBackgroundColor)).frame(height: 60)
          .softWindowEdges()
          .mask(
            LinearGradient(
              stops: [
                .init(color: .black, location: 0),
                .init(color: .black.opacity(0.99), location: 0.68),
                .init(color: .clear, location: 1),
              ], startPoint: .top, endPoint: .bottom)
          )
          .allowsHitTesting(false)
      }
      .overlay(alignment: .top) { header }
      .onGeometryChange(for: CGFloat.self) {
        $0.size.width
      } action: {
        available = $0
      }
      .ignoresSafeArea(.container, edges: .top)
  }
}

// Leave the transcript directly behind the native glass. Only the unglazed
// usage labels need a soft fade, independent of the editor's growing height.
private struct ComposerBackdrop: View {
  private var glass = GlassMode()
  private let canvas = Color(nsColor: .textBackgroundColor)

  var body: some View {
    if glass.active {
      LinearGradient(stops: [
        .init(color: .clear, location: 0),
        .init(color: canvas, location: 0.42),
        .init(color: canvas, location: 1),
      ], startPoint: .top, endPoint: .bottom)
        .frame(maxWidth: 864).frame(height: 50)
        .softWindowEdges().frame(maxHeight: .infinity, alignment: .bottom)
    } else {
      VStack(spacing: 0) {
        LinearGradient(colors: [.clear, canvas], startPoint: .top, endPoint: .bottom).frame(height: 16)
        canvas
      }.padding(.top, -16).softWindowEdges()
    }
  }
}

private struct ComposerHint: ViewModifier {
  func body(content: Content) -> some View {
    content.background {
      ChromeSurface(RoundedRectangle(cornerRadius: 14))
        .padding(.vertical, -3).allowsHitTesting(false)
    }
  }
}

struct NativeHover: ViewModifier {
  @State private var inside = false
  func body(content: Content) -> some View {
    content
      .scrollIndicators(inside ? .visible : .hidden, axes: .vertical)
      .scrollIndicatorsFlash(trigger: inside)
      .background(HoverRegion(inside: $inside))
  }
}
extension View {
  func hoverScroll() -> some View { modifier(NativeHover()) }
}
struct HoverRegion: NSViewRepresentable {
  @Binding var inside: Bool
  var message = false
  var identifier: String?
  final class Region: NSView {
    var change: ((Bool) -> Void)?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    private var message = false
    func installTracking(message: Bool) {
      self.message = message
      // AppKit keeps an inVisibleRect area up to date as the clip changes.
      var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .inVisibleRect]
      if message {
        // A non-clipping AppKit view can inherit the entire scroll clip as
        // its visibleRect. Keep the tracking area inside this message.
        clipsToBounds = true
        options.insert(.activeInKeyWindow)
      } else {
        options.formUnion([.activeAlways, .mouseMoved, .enabledDuringMouseDrag])
      }
      addTrackingArea(NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil))
    }
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if message && window?.isKeyWindow == true {
        DispatchQueue.main.async { [weak self] in self?.syncPointer() }
      }
    }
    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if !message {
        DispatchQueue.main.async { [weak self] in self?.syncPointer() }
      }
    }
    func syncPointer() {
      guard let window, !message || window.isKeyWindow else { return }
      let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
      change?(!isHiddenOrHasHiddenAncestor && bounds.contains(point) && visibleRect.contains(point))
    }
    override func mouseEntered(with event: NSEvent) { change?(true) }
    override func mouseMoved(with event: NSEvent) { change?(true) }
    override func mouseExited(with event: NSEvent) { change?(false) }
  }
  func makeNSView(context: Context) -> Region {
    let view = Region()
    if let identifier { view.identifier = .init(identifier) }
    view.installTracking(message: message)
    return view
  }
  func updateNSView(_ view: Region, context: Context) {
    view.change = { value in if inside != value { inside = value } }
  }
}

// Keep the first scroll away from the bottom local to the two controls.
// Reading follow in Conversation.body would also invalidate the composer.
private struct WhileReadingHistory<Content: View>: View {
  @Binding var follow: Bool
  @ViewBuilder var content: () -> Content
  var body: some View {
    if !follow { content() }
  }
}

struct JumpToBottom: View {
  @Binding var follow: Bool
  @Environment(\.colorScheme) private var scheme
  @ObservedObject var control: ReturnControl
  @ObservedObject var chat: Chat
  var notices: ReplyNotices? = nil
  private var arrival: String? {
    #if LEGACY_SHARED_ARRIVAL
      nil
    #else
      chat.sharedArrival
    #endif
  }
  var body: some View {
    let hidden = follow && !control.restoring
    ZStack(alignment: .bottom) {
      HStack(spacing: 7) {
        #if !LEGACY_SHARED_ARRIVAL
          if let arrival {
            HStack(spacing: 0) {
              Button { control.scroll?.revealSharedArrival(arrival) } label: {
                Label("定位新消息", systemImage: "bookmark.fill")
                  .padding(.leading, 11).padding(.trailing, 4).frame(height: 29)
                  .contentShape(Rectangle())
              }
              .help("跳到离开期间收到的第一条新消息")
              .accessibilityIdentifier("conversation.sharedArrival")
              Button { chat.clearSharedArrival() } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                  .foregroundStyle(.secondary).frame(width: 26, height: 29).contentShape(Rectangle())
              }
              .accessibilityLabel("关闭新消息提示")
            }
            .buttonStyle(.plain).font(.system(size: 12, weight: .medium))
            .background { ChromeSurface(Capsule(), interactive: true) }
          }
        #endif
        if arrival == nil || !hidden { jumpButton(hidden: hidden) }
      }
      notices?.padding(.horizontal, 12).padding(.bottom, hidden && arrival == nil ? 0 : 37)
    }
  }
  private func jumpButton(hidden: Bool) -> some View {
    Button {
      control.scroll?.returnToLatest()
    } label: {
      HStack(spacing: 5) {
        Image(systemName: "arrow.down").font(.system(size: 14, weight: .semibold))
        if control.pending && arrival == nil {
          Text("查看新内容").font(.system(size: 12, weight: .medium))
        }
      }
      .padding(.horizontal, control.pending && arrival == nil ? 11 : 0)
      .frame(minWidth: 29, minHeight: 29)
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .foregroundStyle(scheme == .dark ? Color.white : Color.black.opacity(0.84))
    .background { ChromeSurface(Capsule(), interactive: true) }
    .help("回到最新消息  ⌥⌘↓")
    .accessibilityLabel(control.pending ? "查看新内容，回到最新消息" : "回到最新消息")
    // Keep the button laid out so that the first scroll doesn't have to
    // construct it. A pending restore can move a pinned preview off the bottom.
    .disabled(hidden)
    .allowsHitTesting(!hidden)
    .accessibilityHidden(hidden)
    .opacity(hidden ? 0 : 1)
  }
}

extension View {
  fileprivate func softWindowEdges() -> some View {
    mask {
      HStack(spacing: 0) {
        LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
          .frame(width: 32)
        Color.black
        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
          .frame(width: 32)
      }
    }
  }
}
