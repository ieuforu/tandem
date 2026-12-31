import AppKit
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
    // Interpolate the ink above this line, never the native view's frame.
    return content.transaction { $0.animation = nil }
  }

  // Advance by composed characters, not individual UTF-16 units. A burst
  // shares one dim span after the leading edge instead of one draw per glyph.
  static func fade(_ view: SelectionView, from start: Int, visible: Double) -> NSRange? {
    guard let manager = view.layoutManager, let storage = view.textStorage,
      view.selectedRange().length == 0, !view.isHiddenOrHasHiddenAncestor,
      view.window?.occlusionState.contains(.visible) != false else { return nil }
    let text = storage.string as NSString
    // A new scalar may extend the old last grapheme. Leave it settled.
    let seam = start > 0 ? NSMaxRange(text.rangeOfComposedCharacterSequence(at: start - 1)) : 0
    let limit = max(seam, text.length - 48)
    let first = max(limit, Int(visible))
    guard first < text.length else { return nil }
    var edge = text.rangeOfComposedCharacterSequence(at: first)
    // Never dim an old cluster that straddles the bounded tail.
    if edge.location < limit {
      guard NSMaxRange(edge) < text.length else { return nil }
      edge = text.rangeOfComposedCharacterSequence(at: NSMaxRange(edge))
    }
    let range = NSRange(location: edge.location, length: text.length - edge.location)
    while true {
      // A joined emoji should brighten throughout its advance, just like
      // a single letter. Keep the leading gradient about three units wide.
      let dim = min(1, (Double(NSMaxRange(edge)) - visible) / Double(max(3, edge.length)))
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
    .controlHint(name).accessibilityLabel(name)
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
      .animation(motion.press, value: configuration.isPressed)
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
@MainActor final class MessageHover: Observable {
  enum Target: Hashable {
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
  private var owner: UUID?
  private let changes = ObservationRegistrar()

  // Subscribe each footer to its own turn. Entering a different slice of
  // the same answer only transfers ownership of the eventual exit event.
  subscript(target: Target) -> Bool {
    changes.access(self, keyPath: \.[target])
    return active == target
  }

  private func activate(_ next: Target?) {
    let previous = active
    guard previous != next else { return }
    if let previous { changes.willSet(self, keyPath: \.[previous]) }
    if let next { changes.willSet(self, keyPath: \.[next]) }
    active = next
    if let previous { changes.didSet(self, keyPath: \.[previous]) }
    if let next { changes.didSet(self, keyPath: \.[next]) }
  }

  func clear() {
    owner = nil
    activate(nil)
  }

  func tracking(_ target: Target, owner token: UUID) -> Binding<Bool> {
    Binding(get: { self.owner == token }, set: { inside in
      // AppKit can deliver the old slice's exit after the new one's enter.
      guard inside || self.owner == token else { return }
      self.owner = inside ? token : nil
      self.activate(inside ? target : nil)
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
    let visible = hasFooter && (voiceOver || hover[target])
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
  private var motion = InterfaceMotion()
  @State private var preview: ReplyLink.Preview?
  private typealias Part = ReplyMarkdown.Part
  let text: String
  var project: String? = nil
  var streaming = false
  var columnWidth: CGFloat?
  var paragraphBuffer: ParagraphBuffer?
  var chat: Chat? = nil
  // File previews also use RichReply and may carry a chat for quoting.
  var allowsWidgets = false
  var widgetRow = ""
  private static let inlineMemo = RenderMemo<AttributedString>(count: 2048, bytes: 4 << 20)
  private static let syntaxMemo = RenderMemo<AttributedString>(count: 96, bytes: 12 << 20)
  private static let partsMemo = RenderMemo<[Part]>(count: 600, bytes: 4 << 20)
  private static let sectionsMemo = RenderMemo<[String]>(count: 400, bytes: 4 << 20)
  @State private var liveFence = ReplyMarkdown.LiveFence()
  @State private var tableStream = ReplyMarkdown.TableStream()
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
      let deferSyntax = prefetchOwner?.scrollPriority.deferring == true
      let task = Task.detached(priority: .utility) { () -> Prepared? in
        guard let markdown = ReplyMarkdown.prepare(text) else { return nil }
        var result = Prepared(markdown: markdown)
        if deferSyntax { return result }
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
    let section: Int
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
          CodeDocument(text: body, closed: end != .streaming, showNumbers: showNumbers,
            position: ReplyPosition(section: section, line: 0, breaks: 0, last: false, marker: "")).fixedSize()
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
  @ViewBuilder private func table(_ rows: [[String]], _ columns: [ReplyMarkdown.Column],
    position: ReplyPosition) -> some View {
    if streaming {
      LiveTable { buffer in
        tableDocument(ReplyTypography.table(rows, columns, streaming: true, buffer: buffer, width: columnWidth), position: position)
      }
    } else {
      tableDocument(ReplyTypography.table(rows, columns, width: columnWidth), position: position)
    }
  }
  private func tableDocument(_ grid: ReplyTypography.Table, position: ReplyPosition) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      let content = SelectableRun(value: grid.text, project: project, appending: streaming && grid.tabularRows > 0,
        position: position, tableWidth: grid.width, tabularRows: grid.tabularRows,
        tableRowStarts: grid.rowStarts, streamingTable: streaming)
        .frame(width: grid.width)
        .fixedSize(horizontal: false, vertical: true)
      // Timeline already knows both widths. Avoid asking ViewThatFits to
      // create and measure alternative subtrees on every scroll-in.
      if let columnWidth {
        if grid.width <= columnWidth { content }
        else { ScrollView(.horizontal) { content } }
      } else {
        OverflowScroll { content }
      }
    }.frame(maxWidth: grid.width, alignment: .leading)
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
    let parts = streaming ? liveFence.sections(text)
      : Self.sectionsMemo.value(text) { ReplyMarkdown.sections(text) }
    VStack(alignment: .leading, spacing: blockGap) {
      ForEach(Array(parts.enumerated()), id: \.offset) { i, s in
        if i % 2 == 1 {
          let end = CodeEnd(last: i == parts.count - 1, streaming: streaming)
          let marker: Character = end == .streaming ? Self.openMarker(in: text, tail: s) : "`"
          CodeBlock(source: s, end: end, marker: marker, section: i)
        } else {
          // Keep live table prefixes out of the shared history cache.
          let liveTable = streaming && i == parts.count - 1 && s.utf8.contains(UInt8(ascii: "|"))
          let lines = liveTable ? ReplyMarkdown.parse(s, stream: tableStream) : Self.parse(s)
          VStack(alignment: .leading, spacing: blockGap - 1) {
            ForEach(Array(lines.enumerated()), id: \.offset) { j, part in
              switch part {
              case .formula(let source): equation(source)
              case .table(let rows, let alignments):
                table(rows, alignments, position: position(lines, j, section: i, final: i == parts.count - 1))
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
                if allowsWidgets, let chat, chat.codex, let item = ReplyGenUI(line, streaming: streaming) {
                  NativeGenUICard(item: item, chat: chat).id(item)
                } else if allowsWidgets, let chat, chat.codex, line.hasPrefix(ReplyWidget.prefix) {
                  if streaming {
                    StreamingWidget(slot: .init(chat: chat.id, row: widgetRow, section: i, line: j))
                  } else if let source = ReplyWidget(line, session: chat.sessionID, project: chat.projectDirectory) {
                    let identity = WidgetWeb.Identity(chat: chat.id, account: chat.meter?.account,
                      session: chat.sessionID, row: widgetRow, section: i, line: j, path: Data(source.path.utf8))
                    ReplyWidgetView(source: source, identity: identity, columnWidth: columnWidth, autoload: source.automatic && j == lines.firstIndex {
                      if case .line(let value) = $0 { return value.hasPrefix(ReplyWidget.prefix) }
                      return false
                    }).frame(width: columnWidth, alignment: .leading).id(identity)
                  } else {
                    Label("当前会话无法打开此预览", systemImage: "rectangle.slash").font(.callout).foregroundStyle(.secondary)
                  }
                } else if let project, let ref = ImageReference.parse(line) {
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
                  let animate = live && line.utf8.count < 1024
                  StreamLine(run: SelectableRun(value: value, project: project, appending: live,
                    buffer: last ? paragraphBuffer : nil,
                    position: position(lines, j, section: i, final: i == parts.count - 1)),
                    animatableData: Double(value.length))
                    .animation(animate ? motion.content : nil, value: value.length)
                }
              }
            }
          }
        }
      }
    }.font(Font(style.font())).lineSpacing(lineGap).textSelection(.enabled)
      .environment(\.openURL, ReplyLink.action(project: project) { [$preview] in $preview.wrappedValue = $0 })
      .onChange(of: streaming) {
        if !streaming {
          liveFence.reset()
          tableStream.reset()
        }
      }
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
