import AppKit
import SwiftUI

#if LIVE
  @testable import TandemCore
#endif

@available(macOS 15, *)
private struct StreamInk: TextRenderer, Animatable {
  var visible: Double
  let length: Double
  var animatableData: Double {
    get { visible }
    set { visible = newValue }
  }
  func draw(layout: Text.Layout, in context: inout GraphicsContext) {
    var remaining = layout.reduce(0) { sum, line in sum + line.reduce(0) { $0 + $1.count } }
    let tail = min(14, max(0, length - visible))
    for line in layout {
      for run in line {
        if Double(remaining - run.count) >= tail {
          context.draw(run)
          remaining -= run.count
        } else {
          for glyph in run {
            var layer = context
            layer.opacity *= max(0.32, min(1, 1 - (tail - Double(remaining - 1)) * 0.34))
            layer.draw(glyph)
            remaining -= 1
          }
        }
      }
    }
  }
}
private struct StreamLine: View {
  let rendered: Text
  let length: Int
  let active: Bool
  @Environment(\.accessibilityReduceMotion) private var reduce
  var body: some View {
    if #available(macOS 15, *), active && !reduce {
      rendered.textRenderer(StreamInk(visible: Double(length), length: Double(length)))
        .animation(.easeOut(duration: 0.16), value: length)
        .transition(.opacity.animation(.easeOut(duration: 0.14)))
    } else {
      rendered
    }
  }
}
extension NSColor {
  fileprivate static let tandemFunction = NSColor(name: nil) { appearance in
    appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
      ? NSColor(srgbRed: 0.48, green: 0.82, blue: 0.88, alpha: 1)
      : NSColor(srgbRed: 0.19, green: 0.41, blue: 0.46, alpha: 1)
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

struct RichReply: View {
  let text: String
  var project: String? = nil
  var streaming = false
  private static let inlineMemo = RenderMemo<AttributedString>(count: 2048, bytes: 4 << 20)
  private static let syntaxMemo = RenderMemo<AttributedString>(count: 96, bytes: 12 << 20)
  private static let partsMemo = RenderMemo<[Part]>(count: 600, bytes: 4 << 20)
  private static let sectionsMemo = RenderMemo<[String]>(count: 400, bytes: 4 << 20)
  private func inline(_ s: String) -> Text {
    if let hit = Self.inlineMemo[s] { return Text(hit) }
    let value = try? AttributedString(
      markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
    let ready = value ?? AttributedString(s)
    Self.inlineMemo[s] = ready
    return Text(ready)
  }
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
  nonisolated static func colorize(_ s: String) -> AttributedString {
    var result = AttributedString(s)
    guard s.utf8.count < 60000, let re = lexer else {
      return result
    }
    for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
      guard let r = Range(m.range, in: s), let range = Range(r, in: result) else { continue }
      let c = s[r].first
      if m.range(at: 1).location != NSNotFound {
        result[range].foregroundColor = Color(nsColor: .tandemFunction)
      } else if c == "/" || c == "#" {
        result[range].foregroundColor = .secondary
      } else if c == "\"" || c == "'" {
        result[range].foregroundColor = .orange
      } else {
        result[range].foregroundColor = Color(nsColor: .tandemKeyword)
      }
    }
    return result
  }
  struct CodeText: View {
    let code: String
    let incomplete: Bool
    @State private var rendered: AttributedString?
    var body: some View {
      if incomplete || code.utf8.count >= 60000 {
        Text(verbatim: code)
      } else if code.utf8.count < 1200 {
        SelectableRun(value: ReplyTypography.code(RichReply.highlight(code)), code: true)
      } else if let value = rendered ?? RichReply.syntaxMemo[code] {
        SelectableRun(value: ReplyTypography.code(value), code: true)
      } else {
        Text(verbatim: code).task {
          let source = code
          let value = await Task.detached(priority: .utility) { RichReply.colorize(source) }.value
          guard !Task.isCancelled else { return }
          RichReply.syntaxMemo[source] = value
          rendered = value
        }
      }
    }
  }
  @AppStorage("Tandem.showCodeNumbers") var showNumbers = false
  @ViewBuilder func block(_ s: String, incomplete: Bool, listIndent: CGFloat) -> some View {
    let split = s.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
    let raw = split.count > 1 ? String(split[1]) : s
    let body = raw.hasSuffix("\n") ? String(raw.dropLast()) : raw
    let name = split.count > 1 && !split[0].isEmpty ? String(split[0]) : "代码"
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
            Text(language)
          }.font(.system(size: 13)).foregroundStyle(.secondary)
        }.buttonStyle(.plain).help(showNumbers ? "隐藏行号" : "显示行号")
        Spacer()
        Button {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(body, forType: .string)
        } label: {
          Image(systemName: "doc.on.doc")
        }.buttonStyle(.plain).foregroundStyle(.secondary).help("复制代码")
      }
      OverflowScroll {
        HStack(alignment: .top, spacing: 12) {
          if showNumbers && body.contains("\n") {
            Text(
              (1...body.components(separatedBy: "\n").count).map(String.init).joined(
                separator: "\n")
            )
            .font(.system(size: 12.25, design: .monospaced)).lineSpacing(9).multilineTextAlignment(
              .trailing
            ).foregroundStyle(.secondary).textSelection(.disabled).fixedSize()
          }
          CodeText(code: body, incomplete: incomplete).id(body).font(
            .system(size: 12.25, design: .monospaced)
          ).lineSpacing(9)
            .fixedSize()
        }
      }
    }.padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 14).background(
      .primary.opacity(0.046), in: RoundedRectangle(cornerRadius: 13)
    )
    .padding(.leading, listIndent)
  }
  struct ListItem {
    var marker: String
    var text: String
    var inset: CGFloat
    var task: Bool?
    init?(_ raw: String) {
      let leading = raw.prefix { $0 == " " || $0 == "\t" }
      let line = raw.dropFirst(leading.count)
      guard let split = line.firstIndex(where: { $0 == " " || $0 == "\t" }) else { return nil }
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
  enum Part {
    case list(ListItem)
    case line(String)
    case table([[String]], [Alignment])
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
  static func parse(_ text: String) -> [Part] {
    if let hit = partsMemo[text] { return hit }
    let lines = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .newlines)
      .components(separatedBy: "\n")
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
      let alignments: [Alignment] = rule.map {
        $0.hasSuffix(":") ? ($0.hasPrefix(":") ? .center : .trailing) : .leading
      }
      var rows = [header]
      i += 2
      while i < lines.count, let row = cells(lines[i]) {
        if row.count > header.count { break }
        rows.append(row + Array(repeating: "", count: header.count - row.count))
        i += 1
      }
      parts.append(.table(rows, alignments))
    }
    partsMemo[text] = parts
    return parts
  }
  private static let widthsMemo = RenderMemo<[CGFloat]>(count: 128, bytes: 2 << 20)
  private func table(_ rows: [[String]], _ alignments: [Alignment]) -> some View {
    // Prefix lengths disambiguate cells containing separators or tabs.
    let key =
      rows.flatMap { $0 }.map { String($0.utf8.count) + ":" + $0 }.joined()
      + "/cols=\(alignments.count)"
    let widths = Self.widthsMemo.value(key) {
      alignments.indices.map { c in
        let font = NSFont.systemFont(ofSize: 15, weight: .medium)
        let longest = rows.reduce(CGFloat(0)) {
          max($0, ($1[c] as NSString).size(withAttributes: [.font: font]).width)
        }
        return min(320, max(100, ceil(longest) + 32))
      }
    }
    return VStack(alignment: .trailing, spacing: 4) {
      Button {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(
          rows.map { $0.joined(separator: "\t") }.joined(separator: "\n"), forType: .string)
      } label: {
        Label("复制表格", systemImage: "doc.on.doc").font(.caption)
      }.buttonStyle(.plain).foregroundStyle(.secondary)
      OverflowScroll {
        VStack(alignment: .leading, spacing: 0) {
          ForEach(rows.indices, id: \.self) { r in
            if r > 0 { Divider() }
            HStack(alignment: .top, spacing: 0) {
              ForEach(alignments.indices, id: \.self) { c in
                inline(rows[r][c]).font(.system(size: 14, weight: r == 0 ? .semibold : .regular))
                  .multilineTextAlignment(
                    alignments[c] == .trailing
                      ? .trailing : alignments[c] == .center ? .center : .leading
                  )
                  .fixedSize(horizontal: false, vertical: true)
                  .padding(.horizontal, 12).padding(.vertical, 9)
                  .frame(width: widths[c], alignment: alignments[c])
              }
            }.background(Color.primary.opacity(r == 0 ? 0.07 : r % 2 == 0 ? 0.025 : 0))
          }
        }.fixedSize(horizontal: true, vertical: false)
          .clipShape(RoundedRectangle(cornerRadius: 10))
          .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.14)))
      }
    }.frame(maxWidth: widths.reduce(0, +), alignment: .leading).padding(.vertical, 5)
  }
  var body: some View {
    let parts = Self.sectionsMemo.value(text) { text.components(separatedBy: "```") }
    VStack(alignment: .leading, spacing: 9) {
      ForEach(Array(parts.enumerated()), id: \.offset) { i, s in
        if i % 2 == 1 {
          let preceding = parts[i - 1].split(separator: "\n").last.map(String.init) ?? ""
          let inset = ListItem(preceding).map { $0.inset + 23 } ?? 0
          block(s, incomplete: streaming && i == parts.count - 1, listIndent: inset)
        } else {
          let lines = Self.parse(s)
          VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(lines.enumerated()), id: \.offset) { j, part in
              switch part {
              case .table(let rows, let alignments): table(rows, alignments)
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
                  SelectableRun(value: ReplyTypography.prose(item.text), project: project)
                    .fixedSize(horizontal: false, vertical: true)
                }.padding(.leading, item.inset).padding(.vertical, 2)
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
                } else if line.hasPrefix("> ") {
                  HStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: 2).fill(Color.accentColor.opacity(0.6)).frame(
                      width: 3)
                    inline(String(line.dropFirst(2))).foregroundStyle(.secondary)
                  }.fixedSize(horizontal: false, vertical: true)
                } else if let prefix = ["###### ", "##### ", "#### ", "### ", "## ", "# "].first(
                  where: { line.hasPrefix($0) })
                {
                  inline(String(line.dropFirst(prefix.count))).font(
                    .system(size: prefix.count == 2 ? 20 : 16, weight: .semibold)
                  ).padding(.top, 5)
                } else if line.isEmpty {
                  Color.clear.frame(height: 1)
                } else {
                  if streaming && i == parts.count - 1 && j == lines.count - 1 {
                    StreamLine(rendered: inline(line), length: line.count, active: true)
                  } else {
                    SelectableRun(value: ReplyTypography.prose(line), project: project)
                  }
                }
              }
            }
          }
        }
      }
    }.lineSpacing(8).textSelection(.enabled)
  }
}
private struct SentPhotos: View {
  let items: [Attachment]
  @State private var selected: Attachment?
  private var thumbnails: some View {
    HStack(spacing: 8) {
      ForEach(items) { photo in
        Button {
          selected = photo
        } label: {
          ChatThumbnail(attachment: photo, fill: true).frame(width: 88, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(
              RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(
                .primary.opacity(0.07))
            )
            .contentShape(Rectangle())
        }.buttonStyle(.plain).help("查看图片").accessibilityLabel("查看图片")
      }
    }
  }
  var body: some View {
    ViewThatFits(in: .horizontal) {
      thumbnails.fixedSize()
      ScrollView(.horizontal) { thumbnails }.frame(height: 56).defaultScrollAnchor(.trailing)
    }
    .sheet(item: $selected) { photo in
      ImagePreview(image: NSImage(data: photo.data), title: "图片预览")
    }
  }
}
struct Bubble: View {
  let row: Line
  @Environment(\.colorScheme) private var scheme
  @Environment(\.colorSchemeContrast) private var contrast
  var body: some View {
    switch row.kind {
    case .user:
      HStack(spacing: 0) {
        Spacer(minLength: 42)
        VStack(alignment: .trailing, spacing: 8) {
          if !row.photos.isEmpty { SentPhotos(items: row.photos) }
          if !row.text.isEmpty {
            Text(verbatim: row.text).font(.system(size: 14, weight: .regular)).textSelection(
              .enabled
            ).lineSpacing(8)
              .padding(.horizontal, 16).padding(.vertical, 14)
              .foregroundStyle(.white)
              .background(
                scheme == .dark || contrast == .increased
                  ? Color(red: 0.10, green: 0.41, blue: 0.76)
                  : Color(red: 0.443, green: 0.710, blue: 0.94),
                in: RoundedRectangle(cornerRadius: 20, style: .continuous))
          }
        }.frame(maxWidth: 580, alignment: .trailing)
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
enum ReplyState: Equatable {
  case idle, working, approval, stopping, done, stopped, failed, unknown
  @MainActor static func current(_ chat: Chat, fallback: Self = .idle) -> Self {
    if chat.running {
      if chat.stopping { return .stopping }
      return chat.requests.isEmpty ? .working : .approval
    }
    #if !LEGACY_RUNTIME
      if chat.lastStatus == "unknown" { return .unknown }
    #endif
    guard chat.ready, !chat.lines.isEmpty else { return .idle }
    #if LEGACY_CORE
      return fallback
    #else
      return chat.lastStatus.isEmpty ? .idle : ReplyState.result(chat.lastStatus)
    #endif
  }
  static func result(_ status: String) -> Self {
    switch status {
    case "completed": return .done
    case "interrupted", "cancelled": return .stopped
    case "failed": return .failed
    default: return .unknown
    }
  }
  var badge: (String, String, Color) {
    switch self {
    case .idle: return ("", "circle", .secondary)
    case .working: return ("正在回复…", "waveform", .accentColor)
    case .approval: return ("等待你的确认", "hand.raised.fill", .orange)
    case .stopping: return ("正在停止…", "stop.circle", .secondary)
    case .done: return ("已完成", "checkmark", .secondary)
    case .stopped: return ("已停止", "stop.circle.fill", .secondary)
    case .failed: return ("回复失败", "exclamationmark.circle.fill", .red)
    case .unknown: return ("结果待确认", "questionmark.circle", .orange)
    }
  }
}
private struct WaitingDots: View {
  @Environment(\.accessibilityReduceMotion) private var reduce
  var body: some View {
    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduce)) { tick in
      HStack(spacing: 3) {
        ForEach(0..<3, id: \.self) { i in
          let t = tick.date.timeIntervalSinceReferenceDate
          let pulse = reduce ? 0.65 : 0.5 + 0.5 * sin(t * 5.4 - Double(i) * 0.95)
          Circle().fill(.secondary).frame(width: 5, height: 5)
            .opacity(0.35 + pulse * 0.65).scaleEffect(0.8 + pulse * 0.2)
        }
      }
    }.accessibilityHidden(true)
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
  var question: Line? = nil
  var id: String { rows[0].id }
  static func group(_ source: [Line], pending: Outgoing? = nil) -> [Self] {
    var groups = [Self]()
    var users = 0
    var question: Line?
    for item in source {
      if item.kind == .user { question = item }
      if item.kind == .tool, let previous = groups.last?.rows.first, previous.kind == .tool,
        previous.activityKind == item.activityKind, previous.activityTurn == item.activityTurn
      {
        groups[groups.count - 1].rows.append(item)
      } else {
        groups.append(
          Self(rows: [item], userIndex: item.kind == .user ? users : nil, question: question))
        if item.kind == .user { users += 1 }
      }
    }
    if let pending, users == pending.index {
      groups.append(Self(rows: [pending.row], userIndex: users))
    }
    return groups
  }
}
struct Outgoing {
  let index: Int
  let row: Line
}
struct OutgoingBubble: View {
  let row: Line
  let arriving: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var landed = false
  var body: some View {
    let moving = arriving && !landed && !reduceMotion
    Bubble(row: row)
      .scaleEffect(moving ? 0.88 : 1, anchor: .bottomTrailing)
      .offset(x: moving ? -12 : 0, y: moving ? 44 : 0)
      .opacity(moving ? 0.12 : 1)
      .onAppear {
        guard moving else { return }
        withAnimation(.spring(duration: 0.34, bounce: 0.12)) { landed = true }
      }
  }
}
@MainActor struct MessageTools: ViewModifier {
  let row: Line
  let question: Line?
  let chat: Chat
  var finalBlock = true
  var sideCopy = false
  @State private var hover = false
  @State private var copied = false
  @Environment(\.accessibilityReduceMotion) private var reduce

  private func focus(_ view: NSView?) -> Bool {
    guard let view else { return false }
    if let editor = view as? MessageView, editor.chat === chat {
      editor.window?.makeFirstResponder(editor)
      editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
      editor.scrollRangeToVisible(editor.selectedRange())
      return true
    }
    return view.subviews.contains { focus($0) }
  }
  private func insert(_ source: Line, quoted: Bool) {
    let prefix = chat.draft.isEmpty ? "" : "\n\n"
    let body =
      quoted
      ? source.text.components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n") + "\n\n"
      : source.text
    chat.draft += prefix + body
    chat.photos.append(contentsOf: source.photos)
    DispatchQueue.main.async { _ = focus(NSApp.keyWindow?.contentView) }
  }
  private var current: Line {
    finalBlock ? row : chat.lines.last(where: { $0.id == row.id }) ?? row
  }
  private var copyButton: some View {
    Button {
      let board = NSPasteboard.general
      board.clearContents()
      if !row.text.isEmpty {
        board.setString(current.text, forType: .string)
      } else {
        board.writeObjects(row.photos.compactMap { $0.image })
      }
      copied = true
    } label: {
      Label(copied ? "已复制" : "复制消息", systemImage: copied ? "checkmark" : "doc.on.doc")
    }
    .help("复制消息").accessibilityLabel("复制消息")
  }
  @ViewBuilder private var buttons: some View {
    copyButton
    Button {
      insert(current, quoted: true)
    } label: {
      Label("引用到草稿", systemImage: "quote.opening")
    }
    .help("引用到草稿").accessibilityLabel("引用到草稿")
    if let question {
      Button {
        insert(question, quoted: false)
      } label: {
        Label("编辑原问题再试", systemImage: "arrow.clockwise")
      }
      .help("重试 · 将原问题放回输入框，确认后发送").accessibilityLabel("重试，先编辑")
    }
  }
  func body(content: Content) -> some View {
    content
      .padding(.trailing, sideCopy ? 23 : 0)
      .overlay(alignment: .topTrailing) {
        if sideCopy && hover {
          copyButton.labelStyle(.iconOnly).buttonStyle(.plain)
            .font(.system(size: 12)).foregroundStyle(.secondary)
            .frame(width: 22, height: 20).contentShape(Rectangle())
            .transition(.opacity)
        }
      }
      .contentShape(Rectangle())
      .onHover { value in
        withAnimation(reduce ? nil : .easeOut(duration: 0.12)) { hover = value }
        if !value { copied = false }
      }
      .contextMenu { buttons }
      .task(id: copied) {
        if copied {
          try? await Task.sleep(for: .seconds(1))
          if !Task.isCancelled { copied = false }
        }
      }
  }
}
extension Chat {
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

struct Conversation: View {
  @State private var inspector: InspectorTab?
  @State private var available: CGFloat = 0
  private var inspectorWidth: CGFloat { min(490, max(340, available * 0.37)) }
  @ObservedObject var chat: Chat
  let collapsed: Bool
  let meter: Meter
  private func addImage() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.image]
    panel.allowsMultipleSelection = true
    guard panel.runModal() == .OK else { return }
    for url in panel.urls {
      guard let data = NSImage(contentsOf: url)?.tiffRepresentation,
        let bytes = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
      else {
        chat.error = "无法读取所选图片"
        continue
      }
      chat.photos.append(Attachment(data: bytes))
    }
  }
  @State var follow = true
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var outgoing: Outgoing?
  @State private var arrivingIndex: Int?
  private func sendMessage() {
    if chat.running {
      if chat.canSupplement { chat.supplement() }
      else if chat.codex && !chat.photos.isEmpty { chat.error = "本轮只支持补充文字，请先移除图片。" }
      return
    }
    guard chat.canSend else { return }
    let preview = Outgoing(
      index: chat.lines.lazy.filter { $0.kind == .user }.count,
      row: Line(
        kind: .user, text: chat.draft.trimmingCharacters(in: .whitespacesAndNewlines),
        photos: chat.photos))
    ProjectMode.submit(chat)
    guard chat.running else { return }
    follow = true
    jump &+= 1
    outgoing = preview
    arrivingIndex = preview.index
  }
  @State private var narrow = false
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
  private var header: some View {
    HStack(spacing: 9) {
      VStack(alignment: .leading, spacing: 2) {
        Text(chat.title).font(.system(size: 14, weight: .bold)).lineLimit(1)
        HStack(spacing: 5) {
          Image(systemName: branch.isEmpty ? "folder" : "arrow.triangle.branch")
            .font(.system(size: 10))
          Text(branch.isEmpty ? URL(fileURLWithPath: chat.cwd).lastPathComponent : branch)
            .font(.system(size: 11, design: .monospaced))
        }.foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
      }.contentShape(Rectangle())
        .help("\(chat.title)\n\(chat.cwd)")
        .task(id: chat.running) {
          guard !chat.running || branch.isEmpty else { return }
          let root = URL(fileURLWithPath: chat.cwd, isDirectory: true)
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
      if !follow && phase != .idle && phase != .done && available > 820 { ReplyBadge(state: phase) }
      InspectorButtons(selection: $inspector)
    }.frame(height: 52).padding(.leading, collapsed ? 140 : 16).padding(.trailing, 16)
  }
  private var composer: some View {
    VStack(spacing: 8) {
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
                  Button("重新连接") { chat.retryReading() }.disabled(chat.loadingOlder)
                }
              #endif
            }
          }
          if let ask = chat.requests.first {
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
                Button("拒绝") { chat.respond(ask, allow: false) }
                if ask.yes != nil { Button("允许本次") { chat.respond(ask, allow: true) } }
              }
            }.padding(12).background(
              Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
          }
        }.padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
          .overlay(
            RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.08))
              .allowsHitTesting(false))
      }
      VStack(spacing: 8) {
        if !chat.photos.isEmpty {
          ScrollView(.horizontal) {
            HStack {
              ForEach(chat.photos) { pic in
                ChatThumbnail(attachment: pic).frame(width: 82, height: 62)
                  .overlay(alignment: .topTrailing) {
                    Button {
                      chat.photos.removeAll { $0.id == pic.id }
                    } label: {
                      Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.7))
                    }.buttonStyle(.plain).help("移除图片")
                  }
              }
            }
          }.frame(height: 64)
        }
        let layout =
          narrow ? AnyLayout(VStackLayout(spacing: 5)) : AnyLayout(HStackLayout(spacing: 8))
        layout {
          HStack(spacing: 6) {
            Button(action: addImage) {
              Image(systemName: "plus").font(.system(size: 17, weight: .medium)).frame(
                width: 25, height: 30
              ).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(Color(nsColor: .secondaryLabelColor)).help(
              "添加图片")
            Composer(chat: chat, draft: chat.draft, send: sendMessage)
              .frame(minWidth: 82, maxWidth: .infinity).overlay(alignment: .leading) {
                if chat.draft.isEmpty {
                  Text(chat.running && chat.codex ? "补充当前任务…" : "输入任务…").font(.system(size: 14)).lineLimit(1).foregroundStyle(
                    Color(nsColor: .placeholderTextColor)
                  )
                  .padding(.leading, 5).allowsHitTesting(
                    false)
                }
              }
          }
          HStack(spacing: 11) {
            ChatControls(chat: chat)
            if narrow { Spacer(minLength: 0) }
            ModelControl(chat: chat)
            if chat.running {
              if chat.codex && !chat.draft.isEmpty {
                Button(action: sendMessage) {
                  Image(systemName: "arrow.up.circle.fill").font(.system(size: 27))
                }.buttonStyle(.plain).foregroundStyle(Color.accentColor)
                  .keyboardShortcut(.return, modifiers: .command).disabled(!chat.canSupplement)
                  .help("补充到当前任务，不中断生成")
              }
              Button {
                chat.stop()
              } label: {
                Image(systemName: "stop.circle.fill").font(.system(size: 27))
              }.buttonStyle(.plain).disabled(chat.stopping).help("停止生成")
            } else {
              Button(action: sendMessage) {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 27))
              }.buttonStyle(.plain).foregroundStyle(
                chat.canSend ? Color.accentColor : Color.secondary.opacity(0.5)
              ).keyboardShortcut(
                .return, modifiers: .command
              ).disabled(
                !chat.canSend
              ).help("发送")
            }
          }
        }
      }.padding(.leading, 12).padding(.trailing, 9).padding(.vertical, 7).composerGlass()
        .animation(reduceMotion ? nil : .smooth(duration: 0.24), value: chat.running)
        .onGeometryChange(for: Bool.self) {
          $0.size.width < 585
        } action: {
          narrow = $0
        }
      UsageStrip(chat: chat, meter: meter)
    }.frame(maxWidth: 800).padding(.horizontal, 24).padding(.bottom, 13)
  }
  private var feed: some View {
    Timeline(
      chat: chat, pending: chat.running ? outgoing : nil, arriving: arrivingIndex,
      phase: phase, jump: jump, footer: footerHeight, follow: $follow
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
      if !follow {
        JumpToBottom {
          follow = true
          jump &+= 1
        }.padding(.bottom, footerHeight + 10)
      }
    }
    .overlay(alignment: .bottom) {
      composer.frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) {
          ceil($0.size.height)
        } action: { h in
          if h > 0 { footerHeight = h }
        }
        .background {
          LinearGradient(
            stops: [
              .init(color: .clear, location: 0),
              .init(color: Color(nsColor: .textBackgroundColor).opacity(0.88), location: 0.58),
              .init(color: Color(nsColor: .textBackgroundColor).opacity(0.96), location: 1),
            ], startPoint: .top, endPoint: .bottom
          )
          .padding(.top, -16).softWindowEdges().allowsHitTesting(false)
        }
    }
  }
  var body: some View {
    feed
      .padding(.trailing, inspector != nil && available > 920 ? inspectorWidth + 10 : 0)
      .overlay(alignment: .trailing) {
        if inspector != nil {
          InspectorPane(chat: chat, selection: $inspector)
            .frame(width: inspectorWidth).padding(.trailing, 10).padding(.bottom, 10).padding(
              .top, 53
            )
            .transition(.move(edge: .trailing).combined(with: .opacity))
        }
      }
      .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: inspector)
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

private struct ModelControl: View {
  @ObservedObject var chat: Chat
  private var name: String {
    chat.choice?.name
      ?? (chat.selected.isEmpty
        ? (chat.ready ? chat.engine.rawValue : "模型加载中") : chat.selected)
  }
  private var caption: String {
    let label = name.count > 24 ? String(name.prefix(13)) + "…" + String(name.suffix(8)) : name
    let level = !chat.ready && chat.effort.isEmpty ? "读取中" : chat.effortLabel
    return chat.codex ? label + " " + level : label
  }
  var body: some View {
    Menu {
      if chat.codex, let levels = chat.choice?.levels, !levels.isEmpty {
        Section("推理强度") {
          ForEach(levels, id: \.self) { level in
            Button {
              chat.setEffort(level)
            } label: {
              if level == chat.effort {
                Label(level, systemImage: "checkmark")
              } else {
                Text(level)
              }
            }
          }
        }
      }
      Section("模型") {
        ForEach(chat.choices) { choice in
          Button {
            chat.select(choice.id)
          } label: {
            if choice.id == chat.selected {
              Label(choice.name, systemImage: "checkmark")
            } else {
              Text(choice.name)
            }
          }
        }
      }
    } label: {
      Text(verbatim: caption).font(.system(size: 13, weight: .medium))
        .lineLimit(1).truncationMode(.middle)
    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
      .disabled(!chat.ready || chat.running || chat.choices.isEmpty)
      .help(chat.codex ? "\(chat.selected) · \(chat.effortLabel)\n切换模型或推理强度" : name)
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
  final class Region: NSView {
    var change: ((Bool) -> Void)?
    private var area: NSTrackingArea?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if window != nil { installTracking() }
    }
    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      installTracking()
    }
    private func installTracking() {
      if let area { removeTrackingArea(area) }
      let next = NSTrackingArea(
        rect: .zero,
        options: [
          .activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect,
          .enabledDuringMouseDrag,
        ], owner: self, userInfo: nil)
      addTrackingArea(next)
      area = next
      DispatchQueue.main.async { [weak self] in self?.syncPointer() }
    }
    func syncPointer() {
      guard let window else { return }
      change?(visibleRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)))
    }
    override func mouseEntered(with event: NSEvent) { change?(true) }
    override func mouseMoved(with event: NSEvent) { change?(true) }
    override func mouseExited(with event: NSEvent) { change?(false) }
  }
  func makeNSView(context: Context) -> Region { Region() }
  func updateNSView(_ view: Region, context: Context) {
    view.change = { value in if inside != value { inside = value } }
  }
}

struct JumpToBottom: View {
  @Environment(\.colorScheme) private var scheme
  let action: () -> Void
  var body: some View {
    Button(action: action) {
      Image(systemName: "arrow.down")
        .font(.system(size: 14, weight: .semibold))
        .frame(width: 29, height: 29)
        .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .foregroundStyle(scheme == .dark ? Color.white : Color.black.opacity(0.84))
    .background((scheme == .dark ? Color(white: 0.2) : Color.white).opacity(0.92), in: Circle())
    .overlay(Circle().strokeBorder(Color.primary.opacity(0.12)))
    .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
    .help("回到底部")
    .accessibilityLabel("回到底部")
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

  fileprivate func composerGlass() -> some View {
    self.background {
      RoundedRectangle(cornerRadius: 23, style: .continuous)
        .fill(Color(nsColor: .textBackgroundColor).opacity(0.64))
        .surface(23)
        .shadow(color: .black.opacity(0.075), radius: 12, y: 4)
    }
  }
}
