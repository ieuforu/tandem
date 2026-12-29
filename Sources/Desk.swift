import Combine
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

#if LIVE
  @testable import TandemCore
#endif

private struct SessionStatusHelp: PreferenceKey {
  static let defaultValue: String? = nil
  static func reduce(value: inout String?, nextValue: () -> String?) {
    value = nextValue() ?? value
  }
}
// Keep keyboard navigation tied to the session, but give a row a new
// SwiftUI identity when it moves between pinned and recent sections.
// Otherwise LazyVStack can retain the previous section's button actions.
private struct SidebarRowID: Hashable {
  let row: HistorySearch.Row
  let pinned: Bool
}

private struct SidebarReveal: Equatable {
  let row: SidebarRowID?
  let grouped: Bool
  let request: Int
}

private struct SidebarDirectoryID: Hashable {
  let anchor: SidebarRowID
  let directory: Data
}

private extension View {
  func sessionStatus(_ value: String) -> some View {
    accessibilityLabel(value).preference(key: SessionStatusHelp.self, value: value)
  }
  func searchRow(_ id: HistorySearch.Row, highlight: HistorySearch.Row?, pinned: Bool = false) -> some View {
    background {
      if highlight == id {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        shape.fill(Color.accentColor.opacity(0.12))
          .overlay(shape.strokeBorder(Color.accentColor.opacity(0.5)))
      }
    }.accessibilityAddTraits(highlight == id ? .isSelected : []).id(SidebarRowID(row: id, pinned: pinned))
  }
}
// Chat publishes item boundaries, not every text fragment. Read just the live
// tail here so a background session never needs a second transcript observer.
struct SessionActivity: Equatable {
  let icon: String
  let label: String

  static let working = Self(icon: "ellipsis", label: "运行中")
  static let replying = Self(icon: "text.bubble", label: "正在回复")

  @MainActor static func current(_ chat: Chat) -> Self? {
    guard chat.running else { return nil }
    if chat.stopping { return Self(icon: "stop.circle", label: "正在停止") }
    if chat.codex && chat.activeTurn.isEmpty { return .working }
    // A parallel call can finish before an earlier one. Never resurrect
    // previous turns or a commentary message preceding a finished tool.
    var sawTool = false
    for line in chat.lines.suffix(32).reversed() {
      if chat.codex {
        let turn = line.activityTurn
        if line.kind == .user && turn == nil { continue }
        guard turn == chat.activeTurn[...] else { break }
      } else if line.kind == .user { break }
      if line.kind == .agent {
        if !sawTool && line.browserCompletionTitle == nil { return .replying }
        sawTool = true
        continue
      }
      guard line.kind == .tool else { continue }
      sawTool = true
      guard let tool = line.activity else {
        if line.commandOutput == .fragment { return Self(icon: "terminal", label: "正在执行命令") }
        continue
      }
      guard tool.state == .active else { continue }
      if tool.kind == .other {
        switch tool.title {
        case "生成图片": return Self(icon: "photo.badge.plus", label: "正在生成图片")
        case "压缩上下文": return Self(icon: "arrow.down.right.and.arrow.up.left", label: "正在压缩上下文")
        case "cua_repl · js": return Self(icon: "cursorarrow", label: "正在操作界面")
        default: return Self(icon: line.activityIcon, label: "正在调用工具")
        }
      }
      return Self(icon: line.activityIcon, label: "正在" + line.activityTitle)
    }
    return .working
  }
}

private struct RunningSymbol: View {
  let activity: SessionActivity
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var scheme
  var body: some View {
    Image(systemName: activity.icon)
      .font(.system(size: 12, weight: .medium))
      .foregroundStyle(scheme == .dark ? Color.primary.opacity(0.88) : Color.accentColor)
      .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion)
      .sessionStatus(activity.label)
  }
}

private struct SessionIndicator: View {
  @ObservedObject var chat: Chat
  let unread: Bool
  let status: String
  var body: some View {
    Group {
      if !chat.requests.isEmpty {
        #if !LEGACY_QUESTIONS
          if let form = chat.requests.first?.form {
            Image(systemName: "questionmark.bubble").foregroundStyle(Color.accentColor)
              .sessionStatus(form.blocking ? "等待回答" : "有新提问")
          } else {
            Image(systemName: "hand.raised.fill").foregroundStyle(.orange).sessionStatus("等待审批")
          }
        #else
          Image(systemName: "hand.raised.fill").foregroundStyle(.orange).sessionStatus("等待审批")
        #endif
      } else if !chat.running && status == "waitingOnApproval" {
        Image(systemName: "hand.raised.fill").foregroundStyle(.orange).sessionStatus("等待审批")
      } else if !chat.running && status == "waitingOnUserInput" {
        Image(systemName: "questionmark.bubble").foregroundStyle(Color.accentColor).sessionStatus("等待回答")
      } else if let activity = SessionActivity.current(chat) {
        RunningSymbol(activity: activity)
      } else if let label = chat.link.label {
        Image(systemName: chat.link == .offline ? "bolt.slash" : "arrow.triangle.2.circlepath")
          .sessionStatus(label)
      } else if chat.lastStatus == "failed" || !chat.error.isEmpty {
        Image(systemName: "exclamationmark.circle").foregroundStyle(.red).sessionStatus("执行失败或连接错误")
      } else if unread {
        Circle().fill(Color.accentColor).frame(width: 7, height: 7).sessionStatus("未读")
      } else if chat.hasEditorDraft {
        Image(systemName: "pencil").sessionStatus("有草稿")
      }
    }.font(.system(size: 12)).foregroundStyle(.secondary)
  }
}
private struct RowHitArea: NSViewRepresentable {
  let tab: UUID?
  var buttons: Int
  var tap: (Int) -> Void
  final class Hit: NSView {
    var buttons = 0
    var tap: ((Int) -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
      tap?(event.clickCount)
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
      if let event = NSApp.currentEvent,
        event.type == .rightMouseDown || event.type == .rightMouseUp
          || event.modifierFlags.contains(.control)
      {
        return nil
      }
      // Trailing padding, status, and gap precede the 22 pt action buttons.
      // Antigravity rows only have an archive action.
      if (26..<(26 + CGFloat(buttons) * 22)).contains(frame.maxX - point.x) { return nil }
      return super.hitTest(point)
    }
  }
  func makeNSView(context: Context) -> Hit { Hit() }
  func updateNSView(_ v: Hit, context: Context) {
    v.identifier = tab.map { NSUserInterfaceItemIdentifier("Tandem.Tab.\($0)") }
    v.tap = tap
    v.buttons = buttons
  }
}
@MainActor private func highlighted(_ source: String, query: String) -> Text {
  var label = AttributedString(source)
  if let match = label.range(of: query, options: .caseInsensitive, locale: .current) {
    label[match].backgroundColor = Color.accentColor.opacity(0.19)
    label[match].inlinePresentationIntent = .stronglyEmphasized
  }
  return Text(label)
}
@MainActor private struct SessionFilter {
  let term: HistorySearch.Term
  let mode: SessionScope
  let selected: UUID?
  let alerts: [UUID: String]
  let store: RecentStore

  func matches(_ entry: RecentEntry?, _ tab: Chat?) -> Bool {
    guard let id = entry?.id ?? tab?.sessionID else { return false }
    if entry != nil || tab?.codex == true, id == store.archivingID { return false }
    if entry == nil, let tab, tab.codex, !id.isEmpty, !tab.running, tab.id != selected, !tab.hasDraft,
      tab.requests.isEmpty, !store.isUnread(id, tab: tab, alerts: alerts) { return false }
    guard mode.includes(entry, tab, unread: store.isUnread(id, tab: tab, alerts: alerts)) else { return false }
    return term.matches(entry?.title ?? tab?.title ?? "", tab?.projectDirectory ?? entry?.cwd ?? "")
  }
}
// Only the small glyphs observe modifier changes. Holding Command must
// not filter the history again or change row measurements under the mouse.
private struct SidebarKeyHint: ViewModifier {
  @EnvironmentObject private var keys: SidebarKeys
  let number: Int?
  func body(content: Content) -> some View {
    let show = number != nil && keys.held
    content.opacity(show ? 0 : 1).overlay {
      if show, let number {
        Text(verbatim: String(number)).font(.system(size: 11, weight: .semibold, design: .rounded))
          .monospacedDigit().foregroundStyle(.primary).frame(width: 16, height: 16)
          .background(.primary.opacity(0.10), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
          .accessibilityHidden(true).allowsHitTesting(false)
      }
    }
  }
}

struct RecentRow: View, Equatable {
  let item: RecentEntry
  let query: String
  let generation: Int?
  let isSearchResult: Bool
  let chat: Chat?
  let selected: Bool
  let pinned: Bool
  let unread: Bool
  let store: RecentStore
  let sessions: Sessions
  let model: Model
  var filter = SessionScope.all
  var attached = false
  var grouped = false
  var shortcut: Int?
  @State private var hover = false
  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.shortcut == rhs.shortcut && lhs.attached == rhs.attached && lhs.grouped == rhs.grouped
      && lhs.query == rhs.query && lhs.filter == rhs.filter
      && lhs.generation == rhs.generation && lhs.item == rhs.item
      && lhs.chat === rhs.chat && lhs.selected == rhs.selected
      && lhs.pinned == rhs.pinned && lhs.unread == rhs.unread && lhs.isSearchResult == rhs.isSearchResult
  }
  var engine: Engine { chat?.engine ?? .codex }
  var canManage: Bool { !item.id.isEmpty }
  // A local tab owns its draft directory. Shared tabs follow the attached
  // server, even if the recent list still has an older path.
  static func displayed(_ item: RecentEntry, in chat: Chat?) -> RecentEntry {
    guard let chat else { return item }
    var row = item
    row.cwd = chat.projectDirectory
    return row
  }
  static func validDirectory(_ path: String) -> Bool {
    path.hasPrefix("/") && !path.utf8.contains(0)
  }
  static let invalidDirectory = "会话的工作目录无效，请同步最近会话后再试。"
  static func canOpen(_ row: RecentEntry, in model: Model) -> Bool {
    row.cwd.isEmpty || validDirectory(row.cwd)
      || model.tabs.contains { $0.codex && !$0.ended && $0.sessionID == row.id }
  }
  // Resolve only at action time. A menu can outlive a refresh, a closed
  // tab or even the login that supplied its original directory.
  private func current(matching results: SessionFilter? = nil) -> RecentEntry? {
    guard generation == store.searchGeneration else { return nil }
    if engine == .codex {
      guard item.id != store.archivingID else { return nil }
      if let generation, !store.searchIsCurrent(generation) { return nil }
    }
    let fresh = engine == .codex && canManage ? store.rows.first { $0.id == item.id } : nil
    if let chat {
      guard !chat.ended, chat.sessionID == item.id, model.tabs.contains(where: { $0 === chat }) else { return nil }
      guard results?.matches(fresh, chat) != false else { return nil }
      return Self.displayed(fresh ?? item, in: chat)
    }
    guard let fresh else { return nil }
    let opened = model.tabs.first { $0.codex && !$0.ended && $0.sessionID == item.id }
    guard results?.matches(fresh, opened) != false else { return nil }
    return Self.displayed(fresh, in: opened)
  }
  private var menuItem: RecentEntry? {
    guard let current = current(), SourceText.identical(current.cwd, item.cwd) else { return nil }
    return current
  }
  var menuDirectory: String? {
    guard let path = menuItem?.cwd, Self.validDirectory(path) else { return nil }
    return path
  }
  func action(_ op: Sessions.Operation) {
    guard canManage, let row = menuItem else { return }
    sessions.present(op, engine, row.session)
  }
  func togglePin() {
    guard menuItem != nil, pinned == store.pins.contains(item.id) else { return }
    store.toggle(item.id, generation: generation)
  }
  fileprivate var selection: RecentEntry? {
    let results = SessionFilter(term: .init(query), mode: filter, selected: model.chat?.id,
      alerts: model.alerts, store: store)
    return query == store.query ? current(matching: results) : nil
  }
  func select(focus: Bool = false) {
    guard let row = selection else { return }
    guard chat != nil || Self.canOpen(row, in: model) else {
      sessions.operationNotice = Self.invalidDirectory
      return
    }
    model.finishComposition()
    store.choose(row, tab: chat)
    if isSearchResult || focus {
      if let chat {
        guard model.chat === chat else { return }
      } else if model.chat?.sessionID != item.id { return }
      store.endSearch()
      model.focusComposer()
    }
  }
  var body: some View {
    let query = HistorySearch.Term(self.query).text
    let showPin = canManage && engine == .codex && (hover || pinned)
    let showArchive = canManage && hover
    HStack(spacing: 2) {
      if attached {
        Image(systemName: engine.icon)
          .font(.system(size: 14, weight: .medium))
          .foregroundStyle(engine == .codex ? Color.secondary : Color.indigo)
          .frame(width: 18).modifier(SidebarKeyHint(number: shortcut)).padding(.trailing, 5)
          .accessibilityLabel(engine.rawValue)
      }
      if query.isEmpty {
        Text(verbatim: !grouped && item.id.isEmpty && !item.cwd.isEmpty && item.cwd != NSHomeDirectory()
          ? item.title + " · " + URL(fileURLWithPath: item.cwd).lastPathComponent : item.title)
          .font(.system(size: 14)).lineLimit(1).truncationMode(.tail)
          .frame(maxWidth: .infinity, alignment: .leading)
      } else {
        VStack(alignment: .leading, spacing: 3) {
          highlighted(item.title, query: query).font(.system(size: 14)).lineLimit(1)
          if !item.cwd.isEmpty {
            highlighted(item.cwd, query: query).lineLimit(1).truncationMode(.middle)
              .font(.system(size: 11)).foregroundStyle(.secondary)
          }
        }.frame(maxWidth: .infinity, alignment: .leading)
      }
      if showPin || showArchive {
        HStack(spacing: 0) {
          // Insert Archive on the leading side so the pin stays under the pointer.
          if showArchive {
            Button {
              action(.archive)
            } label: {
              Image(systemName: "archivebox").frame(width: 22, height: 27).contentShape(Rectangle())
            }.help("归档")
          }
          if showPin {
            Button(action: togglePin) {
              Image(systemName: pinned ? (hover ? "pin.slash" : "pin.fill") : "pin")
                .frame(width: 22, height: 27).contentShape(Rectangle())
            }.help(pinned ? "取消置顶" : "置顶")
          }
        }.buttonStyle(.plain).foregroundStyle(.secondary).font(.system(size: 12))
          .accessibilityHidden(true)
      }
      ZStack {
        if let chat {
          SessionIndicator(chat: chat, unread: unread, status: item.status)
        } else if item.status == "waitingOnApproval" {
          Image(systemName: "hand.raised.fill").foregroundStyle(.orange).sessionStatus("等待审批")
        } else if item.status == "waitingOnUserInput" {
          Image(systemName: "questionmark.bubble").foregroundStyle(Color.accentColor).sessionStatus("等待回答")
        } else if item.status == "active" {
          RunningSymbol(activity: .working)
        } else if item.status == "systemError" {
          Image(systemName: "exclamationmark.circle").foregroundStyle(.red).sessionStatus("连接错误")
        } else if unread {
          Circle().fill(Color.accentColor).frame(width: 7, height: 7).sessionStatus("未读")
        }
      }.frame(width: 15).modifier(SidebarKeyHint(number: attached ? nil : shortcut))
    }.padding(.horizontal, 9).frame(height: query.isEmpty ? 32 : 48)
      .background(
        selected ? (attached ? Color.primary.opacity(0.12) : Color.accentColor.opacity(0.12))
          : Color.primary.opacity(hover ? 0.045 : 0),
        in: RoundedRectangle(cornerRadius: attached ? 8 : 10, style: .continuous)
      )
      .contentShape(Rectangle())
      // Put the tooltip on the actual click target, above the status symbol.
      .overlayPreferenceValue(SessionStatusHelp.self) { status in
        RowHitArea(tab: chat?.id, buttons: (showPin ? 1 : 0) + (showArchive ? 1 : 0)) { n in
          // Closing a search can put another row beneath the second click.
          if n == 2 {
            if canManage, model.chat?.engine == engine, model.chat?.sessionID == item.id { action(.rename) }
          } else { select() }
        }.help([status, item.title, item.cwd].compactMap { $0 }.joined(separator: "\n"))
      }
      .accessibilityElement(children: .combine)
      .accessibilityHint(shortcut.map { "⌘\($0)" } ?? "")
      .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
      .accessibilityAction { select() }
      .accessibilityActions {
        if canManage {
          if engine == .codex {
            Button(pinned ? "取消置顶" : "置顶", action: togglePin)
          }
          Button("重命名") { action(.rename) }
          Button("归档") { action(.archive) }
        }
      }
      .onHover { inside in
        hover = inside
        if engine == .codex && canManage { store.hover(inside ? item : nil) }
      }
      .contextMenu {
        if engine == .codex && canManage {
          Button(pinned ? "取消置顶" : "置顶", systemImage: pinned ? "pin.slash" : "pin", action: togglePin)
        }
        if Self.validDirectory(item.cwd) {
          Button("在此目录新建对话", systemImage: "folder.badge.plus") {
            guard let path = menuDirectory else { return }
            model.beginConversation(in: path, store: store)
          }
          Button("在访达中显示目录", systemImage: "folder") {
            guard let path = menuDirectory else { return }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path, isDirectory: true)])
          }
          Button("复制目录路径", systemImage: "doc.on.doc") {
            guard let path = menuDirectory else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(path, forType: .string)
          }
          Divider()
        }
        if canManage { SessionActions(action: action) }
        if canManage {
          Button("复制会话 ID", systemImage: "doc.on.doc") {
            guard menuItem != nil else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(item.id, forType: .string)
          }
        }
        if let chat {
          Button("关闭会话", systemImage: "xmark") {
            if menuItem != nil { model.dismiss(chat) }
          }.disabled(chat.running)
        }
        Divider()
        Button("已归档…", systemImage: "archivebox") { sessions.present(.library, engine) }
      }
  }
}
private struct SidebarToggle: View {
  let hidden: Bool
  let action: () -> Void
  var circular = false
  @State private var hovered = false
  var body: some View {
    Button(action: action) {
      Image(systemName: "sidebar.left").font(.system(size: 14, weight: .medium))
        .foregroundStyle(hovered ? Color.primary : Color.secondary)
        .frame(width: hidden ? 36 : 28, height: hidden ? 36 : 28)
        .background(Color.primary.opacity(hovered ? 0.065 : 0), in: RoundedRectangle(cornerRadius: hidden || circular ? 18 : 7))
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
    .keyboardShortcut("s", modifiers: [.command, .control])
    .accessibilityLabel(hidden ? "展开侧栏" : "收起侧栏")
    .help(hidden ? "展开侧栏  ⌃⌘S" : "收起侧栏  ⌃⌘S")
  }
}

// Handle commands only in this field's editor. AppKit's input method gets
// first use of ↑, ↓, Return and Escape while choosing a candidate.
private struct SessionSearchField: NSViewRepresentable {
  let prompt: String
  @Binding var text: String
  @Binding var focused: Bool
  let move: (Int) -> Void
  let submit: () -> Void
  let cancel: () -> Void
  var inChat = false
  var selectRequest = 0
  var composing: Binding<Bool>?

  @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
    var parent: SessionSearchField
    var lastSelection = 0
    init(_ parent: SessionSearchField) { self.parent = parent }
    func controlTextDidBeginEditing(_ notification: Notification) {
      if !parent.focused { parent.focused = true }
    }
    func controlTextDidEndEditing(_ notification: Notification) {
      if parent.composing?.wrappedValue == true { parent.composing?.wrappedValue = false }
      if let field = notification.object as? NSTextField,
        !SourceText.identical(parent.text, field.stringValue) {
        parent.text = field.stringValue
      }
      if parent.focused { parent.focused = false }
    }
    func controlTextDidChange(_ notification: Notification) {
      guard let field = notification.object as? NSTextField else { return }
      // While choosing an IME candidate leave both the current results and
      // the CLI history search alone. Only the field editor owns that text.
      let editor = field.currentEditor() as? NSTextView
      let marked = editor?.hasMarkedText() == true
      if let composing = parent.composing, composing.wrappedValue != marked { composing.wrappedValue = marked }
      guard !marked else { return }
      let value = editor?.string ?? field.stringValue
      if !SourceText.identical(parent.text, value) { parent.text = value }
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
      guard !textView.hasMarkedText() else { return false }
      if parent.composing?.wrappedValue == true { parent.composing?.wrappedValue = false }
      if !SourceText.identical(parent.text, textView.string) { parent.text = textView.string }
      switch command {
      case #selector(NSResponder.moveUp(_:)): parent.move(-1)
      case #selector(NSResponder.moveDown(_:)): parent.move(1)
      case #selector(NSResponder.insertNewline(_:)):
        if parent.inChat, NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
          parent.move(-1)
        } else { parent.submit() }
      case #selector(NSResponder.cancelOperation(_:)): parent.cancel()
      default: return false
      }
      return true
    }
  }

  func makeCoordinator() -> Coordinator { Coordinator(self) }
  func makeNSView(context: Context) -> NSTextField {
    let field = NSTextField(string: "")
    field.delegate = context.coordinator
    field.isBezeled = false
    field.isBordered = false
    field.drawsBackground = false
    field.focusRingType = .none
    field.usesSingleLineMode = true
    field.font = .systemFont(ofSize: 14)
    field.setContentHuggingPriority(.defaultLow, for: .horizontal)
    field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    field.setAccessibilityLabel(inChat ? "在当前对话中查找" : "搜索会话")
    return field
  }
  func updateNSView(_ field: NSTextField, context: Context) {
    context.coordinator.parent = self
    if field.placeholderString != prompt { field.placeholderString = prompt }
    if !SourceText.identical(field.stringValue, text), (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
      field.stringValue = text
    }
    let select = selectRequest != context.coordinator.lastSelection
    context.coordinator.lastSelection = selectRequest
    if focused, field.currentEditor() == nil || select {
      DispatchQueue.main.async { [weak field] in
        guard let field, focused, !field.isHiddenOrHasHiddenAncestor, let window = field.window,
          window.attachedSheet == nil else { return }
        if field.currentEditor() == nil {
          guard (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
          window.makeFirstResponder(field)
        }
        if select, let editor = field.currentEditor() as? NSTextView, !editor.hasMarkedText() {
          editor.selectAll(nil)
        }
      }
    }
  }
}

#if !LEGACY_CHAT_FIND
@MainActor final class ChatFinder: ObservableObject {
  let chat: Chat
  private weak var model: Model?
  @Published var focused = true
  @Published var composing = false
  @Published private(set) var selectRequest = 0
  @Published private(set) var matches = TranscriptMatches()
  @Published private(set) var searching = false
  @Published var query = "" {
    didSet {
      guard !SourceText.identical(query, oldValue) else { return }
      cancelScan()
      matches = TranscriptMatches()
      selection = nil
      revision = -1
      movement = nil
      page = nil
      revealNext = Timeline.FindPosition(chat)
      schedule(after: 110)
    }
  }
  private var work: Task<Void, Never>?
  private var selection: TranscriptMatches.Selection?
  private var revealNext: Timeline.FindPosition?
  private var page: (id: UUID, target: Timeline.FindPosition, step: Int?)?
  private var movement: (revision: Int, step: Int)?
  private var revision = -1
  private var active: Bool {
    !chat.ended && model?.chat === chat && model?.workspaceSuspended == false
  }
  private var term: String {
    query.utf8.count > 4096 ? "" : query.trimmingCharacters(in: .whitespacesAndNewlines)
  }
  var status: String {
    if query.utf8.count > 4096 { return "请缩短关键词" }
    if term.isEmpty { return "" }
    if searching { return "查找中…" }
    if matches.hits.isEmpty { return "无结果" }
    return "\(matches.index + 1)/\(matches.hits.count)" + (matches.clipped ? "+" : "")
  }
  init(_ chat: Chat, model: Model) {
    self.chat = chat
    self.model = model
  }
  func refocus() {
    focused = true
    selectRequest &+= 1
  }
  func useSelection(_ selected: TranscriptMatches.Selection, step: Int = 0) {
    query = selected.term
    cancelScan()
    selection = selected
    page = nil
    revealNext = step == 0 ? nil : Timeline.FindPosition(chat)
    movement = (chat.toolBarrier, step)
    searching = true
    schedule(after: 0)
    refocus()
  }
  private func cancelScan() {
    work?.cancel()
    work = nil
    searching = false
  }
  func stop() {
    model = nil
    focused = false
    page = nil
    cancelScan()
  }
  func suspend(_ suspended: Bool) {
    if suspended {
      cancelScan()
      revision = -1
      movement = nil
      page = nil
      revealNext = nil
    } else if revision != chat.toolBarrier { schedule(after: 0) }
  }
  func loadEarlier(_ read: @escaping @MainActor (Chat) async -> Bool = { await $0.older() }) {
    guard active, !chat.loadingOlder, page == nil else { return }
    let id = UUID()
    page = (id, Timeline.FindPosition(chat), movement?.step)
    Task { [weak self, chat] in
      guard self?.page?.id == id else { return }
      let loaded = self?.active == true ? await read(chat) : false
      guard let self, let request = self.page, request.id == id else { return }
      self.page = nil
      guard loaded, self.active else { return }
      self.cancelScan()
      if self.matches.selected == nil && self.selection == nil {
        self.revealNext = request.target
        self.movement = request.step.map { (self.chat.toolBarrier, $0) }
      }
      self.schedule(after: 0)
    }
  }
  func changed() {
    // Command output and tool-only tails contain no searchable messages.
    // The barrier has already advanced when the transcript publisher fires.
    if revision != chat.toolBarrier { schedule(after: 400) }
  }
  func move(_ step: Int) {
    guard active, !composing, !term.isEmpty else { return }
    if matches.hits.isEmpty || revision != chat.toolBarrier || selection != nil {
      // A page can arrive between two key presses. Restore the original
      // hit in the new order before stepping, including at either end.
      // Return immediately after paste opens the first result.
      let target = Timeline.FindPosition(chat)
      let scanning = movement?.revision == chat.toolBarrier && work != nil
      let delta: Int
      if matches.hits.isEmpty && selection == nil {
        // Only the first command chooses an edge. Retain later steps even
        // if an empty scan finishes before an older page arrives.
        let previous = movement?.step ?? page?.step
        delta = previous.map { $0 &+ step } ?? (step < 0 ? -1 : 0)
        page?.target = target
        page?.step = delta
      } else { delta = (movement?.step ?? 0) &+ step }
      movement = (chat.toolBarrier, delta)
      revealNext = target
      if scanning { return }
      cancelScan()
      schedule(after: 0)
      return
    }
    matches.move(step)
    if !show() {
      revealNext = Timeline.FindPosition(chat)
      schedule(after: 0)
    }
  }
  private func show() -> Bool {
    guard active, let hit = matches.selected else { return false }
    return Timeline.reveal(hit, query: term, in: chat)
  }
  private func schedule(after delay: Int) {
    guard active, work == nil, !query.isEmpty else { return }
    let needle = term
    guard !needle.isEmpty else { return }
    if revealNext != nil { searching = true }
    work = Task { [weak self] in
      if delay > 0 {
        do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
      }
      guard let self, !Task.isCancelled else { return }
      guard self.active else { self.cancelScan(); return }
      let version = self.chat.toolBarrier
      let scan: Task<TranscriptMatches, Error>
      if self.revision >= 0, let last = self.chat.lines.last, last.kind == .agent,
        self.chat.textAppends.accepts(last.id, since: self.revision) {
        let row = self.chat.lines.count - 1
        scan = Task.detached(priority: .userInitiated) { [previous = self.matches] in
          try previous.rescanningLast(needle, row: row, id: last.id, text: last.text)
        }
      } else {
        scan = Task.detached(priority: .userInitiated) { [lines = self.chat.lines] in
          try TranscriptMatches.scan(needle, count: lines.count) { i in
            let line = lines[i]
            return line.kind == .tool ? nil : (line.id, line.text)
          }
        }
      }
      var next: TranscriptMatches
      do {
        next = try await withTaskCancellationHandler {
          try await scan.value
        } onCancel: { scan.cancel() }
      } catch {
        if !Task.isCancelled { self.cancelScan() }
        return
      }
      guard !Task.isCancelled else { return }
      guard self.active else { self.cancelScan(); return }
      if let selection = self.selection {
        next.select(selection)
        self.selection = nil
      } else { next.restore(self.matches.selected) }
      next.move(self.movement?.step ?? 0)
      self.movement = nil
      self.matches = next
      self.revision = version
      // A prepend may have moved the target during this scan. Retry a
      // stale reveal once the current page has been scanned. A passive
      // refresh (including the first hit in a live reply) never scrolls.
      let changed = self.chat.toolBarrier != version
      if let target = self.revealNext {
        let retry = next.selected != nil && target.current && !self.show() && changed
        if !retry { self.revealNext = nil }
      }
      self.searching = false
      self.work = nil
      if changed { self.schedule(after: self.revealNext != nil ? 0 : 400) }
    }
  }

  var excerpt: TranscriptMatches.Excerpt? {
    guard let hit = matches.selected, chat.lines.indices.contains(hit.row) else { return nil }
    let line = chat.lines[hit.row]
    guard line.kind != .tool, SourceText.identical(line.id, hit.id) else { return nil }
    return hit.excerpt(in: line.text, query: term)
  }
}

private struct ChatFindBar: View {
  @ObservedObject var finder: ChatFinder
  @ObservedObject var chat: Chat
  let close: () -> Void

  var body: some View {
    VStack(alignment: .trailing, spacing: 4) {
      HStack(spacing: 5) {
        Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
        SessionSearchField(prompt: "查找已加载的消息", text: $finder.query, focused: $finder.focused,
          move: finder.move, submit: { finder.move(1) }, cancel: close, inChat: true,
          selectRequest: finder.selectRequest, composing: $finder.composing)
          .frame(minWidth: 100, maxWidth: 205, minHeight: 24)
        if !finder.query.isEmpty {
          Button {
            finder.query = ""
            finder.refocus()
          } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
            .disabled(finder.composing).accessibilityLabel("清空查找")
          Text(verbatim: finder.status).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            .fixedSize().help(finder.matches.clipped ? "仅显示前一万处，请缩短查找范围" : "在已加载的消息中查找")
        }
        Divider().frame(height: 16)
        Group {
          Button { finder.move(-1) } label: {
            Image(systemName: "chevron.up").frame(width: 23, height: 24).contentShape(Rectangle())
          }.accessibilityLabel("上一个匹配项").help("上一个  ⇧⌘G")
          Button { finder.move(1) } label: {
            Image(systemName: "chevron.down").frame(width: 23, height: 24).contentShape(Rectangle())
          }.accessibilityLabel("下一个匹配项").help("下一个  ⌘G")
        }.disabled(finder.composing || finder.matches.selected == nil)
        Button("完成", action: close).font(.callout.weight(.medium)).help("关闭查找  Esc")
      }.buttonStyle(.plain)
      if let excerpt = finder.excerpt {
        HStack(spacing: 0) {
          Text(verbatim: excerpt.before).truncationMode(.head).foregroundStyle(.secondary)
          Text(verbatim: excerpt.match).fontWeight(.semibold).background(Color.yellow.opacity(0.45))
            .layoutPriority(1)
          Text(verbatim: excerpt.after).foregroundStyle(.secondary)
          Spacer(minLength: 0)
        }.font(.caption).lineLimit(1).accessibilityElement(children: .combine)
      }
      if !chat.earlier.isEmpty && !finder.query.isEmpty {
        HStack(spacing: 6) {
          if chat.loadingOlder { ProgressView().controlSize(.mini) }
          Button(chat.loadingOlder ? "正在载入…" : chat.olderError.isEmpty ? "载入更早消息" : "重试载入更早消息") {
            finder.loadEarlier()
          }.buttonStyle(.link).disabled(!chat.ready || chat.loadingOlder || !chat.historyReady)
        }.font(.caption)
      }
    }
    .frame(maxWidth: 380)
    .padding(.horizontal, 12).padding(.vertical, 7)
    .chrome(12)
    .onReceive(chat.transcript.$value) { _ in finder.changed() }
  }
}
#endif

private struct WorkspaceStatus: View {
  @ObservedObject var model: Model
  var body: some View {
    HStack(spacing: 12) {
      #if !LEGACY_PROJECT_CHECK
        if let path = model.slowProjectPath {
          HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text("正在检查目录 \(path)").lineLimit(1).truncationMode(.middle).help(path)
            Button("取消") { model.cancelProjectCheck() }
              .foregroundStyle(Color.accentColor).accessibilityLabel("取消打开目录")
          }.padding(.bottom, 6)
        }
      #endif
      if model.saveError {
        Button { _ = model.save() } label: {
          Label("草稿保存失败，重试", systemImage: "arrow.clockwise")
        }.foregroundStyle(.red).padding(.bottom, 6)
          .help("请检查磁盘空间和工作区目录的写入权限，确认没有其他实例正在保存，然后重试。")
        Button {
          NSWorkspace.shared.activateFileViewerSelecting([model.storage.deletingLastPathComponent()])
        } label: {
          Image(systemName: "folder").frame(width: 22, height: 22).contentShape(Rectangle())
        }.padding(.bottom, 6).help("在访达中显示工作区目录").accessibilityLabel("在访达中显示工作区目录")
      }
      #if !LEGACY_WORKSPACE_RECOVERY
        if let backup = model.workspaceRecovery {
          HStack(spacing: 4) {
            Button {
              NSWorkspace.shared.activateFileViewerSelecting([backup])
            } label: {
              Label("已保留工作区备份", systemImage: "folder")
            }.help("在访达中显示备份").accessibilityLabel("在访达中显示工作区备份")
            Button { model.workspaceRecovery = nil } label: {
              Image(systemName: "xmark").frame(width: 22, height: 22).contentShape(Rectangle())
            }.help("关闭提示").accessibilityLabel("关闭工作区备份提示")
          }.padding(.bottom, 6)
        }
      #endif
    }.buttonStyle(.plain).font(.caption)
  }
}

// Group only the already-filtered entries. Keep byte-distinct directories
// separate even when their names have the same Unicode representation.
struct SidebarProject: Identifiable {
  struct Item: Identifiable {
    let entry: RecentEntry
    let tab: Chat?
    let id: HistorySearch.Row
  }
  let id: Data
  let path: String
  var title: String
  var items: [Item] = []

  static func key(_ path: String) -> Data { Data(SHA256.hash(data: Data(path.utf8))) }

  @MainActor static func groups(local: [Chat], recents: [RecentEntry], opened: [String: Chat]) -> [Self] {
    var groups: [Self] = []
    var indices: [Data: Int] = [:]
    var names: [String: Int] = [:]
    let home = NSHomeDirectory()
    func add(_ item: Item) {
      let path = item.entry.cwd
      let key = Data(path.utf8)
      if let index = indices[key] {
        groups[index].items.append(item)
        return
      }
      let title = path.isEmpty ? "其他会话" : path == home ? "~" : (path as NSString).lastPathComponent
      indices[key] = groups.count
      names[title, default: 0] += 1
      groups.append(Self(id: Self.key(path), path: path, title: title, items: [item]))
    }
    for tab in local {
      let entry = RecentEntry(Session(id: tab.sessionID, title: tab.title, cwd: tab.projectDirectory))
      add(Item(entry: entry, tab: tab, id: .local(tab.id)))
    }
    for entry in recents {
      add(Item(entry: entry, tab: opened[entry.id], id: .recent(entry.id)))
    }
    for i in groups.indices where names[groups[i].title, default: 0] > 1 && !groups[i].path.isEmpty {
      groups[i].title = (groups[i].path as NSString).abbreviatingWithTildeInPath
    }
    return groups
  }
}

// Keep the sidebar local. Neither the saved layout nor a drag needs a
// project path, a conversation title or the identity of the signed-in user.
struct ProjectArrangement: Codable, Equatable {
  var order: [Data] = []
  var folded: Set<Data> = []
  private static let limit = 1024

  static func load(_ key: String?, defaults: UserDefaults = .standard) -> Self {
    guard let key, let data = defaults.data(forKey: key), data.count <= 128 * 1024,
      let layout = try? PropertyListDecoder().decode(Self.self, from: data),
      layout.order.count <= limit, layout.folded.count <= limit,
      Set(layout.order).count == layout.order.count else { return Self() }
    return layout
  }
  func save(_ key: String?, defaults: UserDefaults = .standard) {
    guard let key else { return }
    if order.isEmpty && folded.isEmpty { defaults.removeObject(forKey: key); return }
    if let data = try? PropertyListEncoder().encode(self) { defaults.set(data, forKey: key) }
  }
  func arrange(_ groups: [SidebarProject]) -> [SidebarProject] {
    guard !order.isEmpty else { return groups }
    var items = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0) })
    let known = order.compactMap { items.removeValue(forKey: $0) }
    return known + groups.filter { items[$0.id] != nil }
  }
  mutating func move(_ source: Data, to target: Data, in ids: [Data]) -> Bool {
    guard source != target, let from = ids.firstIndex(of: source), let to = ids.firstIndex(of: target),
      ids.count <= Self.limit else { return false }
    var visible = ids
    visible.insert(visible.remove(at: from), at: to)
    // Retain the slots of earlier pages temporarily absent during a refresh.
    let set = Set(ids)
    var next = visible.makeIterator()
    var reordered = order.compactMap { set.contains($0) ? next.next() : $0 }
    reordered.append(contentsOf: next)
    order = reordered.count <= Self.limit ? reordered : visible
    return true
  }
  mutating func toggle(_ id: Data) {
    if folded.remove(id) == nil, folded.count < Self.limit { folded.insert(id) }
  }
}

// Own the state above the collapsible sidebar so closing it during a
// temporary disconnect does not discard the user's manual ordering.
@MainActor final class SidebarLayout: ObservableObject {
  @Published private(set) var value = ProjectArrangement()
  private var key: String?
  func restore(_ next: String?) {
    guard next != key else { return }
    key = next
    value = ProjectArrangement.load(next)
  }
  func change(_ expected: String?, _ edit: (inout ProjectArrangement) -> Void) {
    guard key == expected else { return }
    var next = value
    edit(&next)
    guard next != value else { return }
    value = next
    next.save(key)
  }
}

private struct ProjectDrag: Codable, Transferable {
  let owner: UUID
  let id: Data
  static var transferRepresentation: some TransferRepresentation {
    CodableRepresentation(contentType: UTType(exportedAs: "local.tandem.sidebar-project"))
      .visibility(.ownProcess)
  }
}

// Only navigate to actionable requests on open tabs. The server's recent
// list can be stale or belong to a client that has already responded.
@MainActor enum WaitingChats {
  static func eligible(_ tab: Chat, archiving: String?) -> Bool {
    guard !tab.ended, !tab.requests.isEmpty else { return false }
    if tab.codex, let archiving, tab.sessionID == archiving { return false }
    #if !LEGACY_SESSION_WRITER
      if tab.requiresAccountConfirmation { return false }
    #endif
    return true
  }

  static func next(_ tabs: [Chat], selected: UUID?, archiving: String?) -> (id: UUID, count: Int)? {
    var first: UUID?, after: UUID?, count = 0, seen = false
    for tab in tabs {
      if eligible(tab, archiving: archiving) {
        count += 1
        if first == nil { first = tab.id }
        if seen && after == nil { after = tab.id }
      }
      if tab.id == selected { seen = true }
    }
    return (after ?? first).map { ($0, count) }
  }
}

// Share the exact rendered order between badges and the native menu. Keep
// only the nine targets and revalidate them at use time, just like a click.
@MainActor private final class SidebarKeys: ObservableObject {
  struct Target: Equatable {
    let id: HistorySearch.Row
    let row: RecentRow
  }
  @Published private(set) var held = false
  private weak var model: Model?
  private weak var window: NSWindow?
  private var targets = [Target]()
  private var monitor: Any?

  static func eligible(_ chat: Chat?, in model: Model) -> Bool {
    guard let chat else { return true }
    #if !LEGACY_PROJECT_TABS
      if model.previousLoginTabs.contains(chat.id) { return false }
    #endif
    #if !LEGACY_SESSION_WRITER
      if chat.requiresAccountConfirmation { return false }
    #endif
    return !chat.ended
  }
  private func resolve(_ number: Int) -> (RecentRow, RecentEntry, Chat?)? {
    guard (1...9).contains(number), number <= targets.count, let model else { return nil }
    let row = targets[number - 1].row
    guard let entry = row.selection else { return nil }
    let tab = row.chat ?? model.tabs.first { $0.codex && $0.sessionID == entry.id }
    guard Self.eligible(tab, in: model), tab != nil || RecentRow.canOpen(entry, in: model) else { return nil }
    return (row, entry, tab)
  }
  func item(_ number: Int) -> (title: String, cwd: String, selected: Bool)? {
    guard let (_, entry, tab) = resolve(number) else { return nil }
    return (entry.title, entry.cwd, tab != nil && tab === model?.chat)
  }
  func select(_ number: Int) {
    guard let (row, _, _) = resolve(number) else { return }
    model?.cancelProjectCheck()
    row.select(focus: true)
  }
  private func commandOnly(_ flags: NSEvent.ModifierFlags) -> Bool {
    flags.intersection([.command, .option, .control, .shift, .function]) == .command
  }
  func syncModifiers() {
    let active = window?.isKeyWindow == true && NSApp.modalWindow == nil && window?.attachedSheet == nil
    let show = active && commandOnly(NSEvent.modifierFlags)
    if held != show { held = show }
  }
  func update(_ rows: [Target]?, in model: Model) {
    guard let rows else { stop(); return }
    #if !LEGACY_WORKSPACE
      window = model.workspaceWindow
    #endif
    self.model = model
    targets = rows
    guard monitor == nil else { return }
    syncModifiers()
    var events: NSEvent.EventTypeMask = .flagsChanged
    #if LEGACY_NUMBERED_SIDEBAR
      // Already-running development hosts still route digits by tab order.
      events.insert(.keyDown)
    #else
      model.numberedSidebar = self
    #endif
    monitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
      guard let self, let window = self.window, window === (event.window ?? NSApp.keyWindow),
        NSApp.keyWindow == nil || NSApp.keyWindow === window,
        window.attachedSheet == nil, NSApp.modalWindow == nil else { return event }
      let command = self.commandOnly(event.modifierFlags)
      if event.type == .flagsChanged {
        if self.held != command { self.held = command }
      }
      #if LEGACY_NUMBERED_SIDEBAR
        if event.type == .keyDown, command, let key = event.charactersIgnoringModifiers,
          key.count == 1, let n = Int(key), (1...9).contains(n) {
          if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor && editor.hasMarkedText() {
            return event
          }
          if !event.isARepeat { self.select(n) }
          return nil
        }
      #endif
      return event
    }
  }
  func stop() {
    if let monitor { NSEvent.removeMonitor(monitor) }
    monitor = nil
    #if !LEGACY_NUMBERED_SIDEBAR
      if model?.numberedSidebar === self { model?.numberedSidebar = nil }
    #endif
    targets.removeAll()
    model = nil
    window = nil
    if held { held = false }
  }
}
#if !LEGACY_NUMBERED_SIDEBAR
  extension SidebarKeys: NumberedSidebar {}
#endif

struct SidebarFooter: View {
  let meter: Meter
  @ObservedObject var store: RecentStore
  let sessions: Sessions
  @Binding var style: SidebarStyle
  private var glass = GlassMode()

  var body: some View {
    VStack(spacing: 8) {
      Rectangle().fill(.primary.opacity(0.10)).frame(height: 0.5).padding(.horizontal, 4)
        .accessibilityHidden(true)
      HStack(spacing: 3) {
        WeekButton(meter: meter)
        Spacer(minLength: 0)
        Button {
          store.notificationError = nil
          store.completionAlerts.configure()
        } label: {
          Image(systemName: store.alertsAllowed ? "bell" : "bell.slash")
        }.buttonStyle(SidebarFooterStyle())
          .help(store.notificationError ?? (store.alertsAllowed ? "管理 macOS 通知" : "开启 macOS 后台完成通知"))
          .accessibilityLabel("macOS 后台完成通知")
          .accessibilityValue(store.alertsAllowed ? "已开启" : "未开启")
        Button {
          sessions.present(.library, .codex)
        } label: {
          Image(systemName: "archivebox")
        }.buttonStyle(SidebarFooterStyle()).help("已归档").accessibilityLabel("已归档会话")
        Button {
          NotificationCenter.default.post(name: Notification.Name("Tandem.openSettings"), object: nil)
        } label: {
          Image(systemName: "gearshape")
        }.buttonStyle(SidebarFooterStyle()).help("设置  ⌘,").accessibilityLabel("设置")
          .contextMenu {
            Picker("侧栏样式", selection: $style) {
              ForEach(SidebarStyle.allCases, id: \.self) { layout in Text(layout.title).tag(layout) }
            }.pickerStyle(.inline)
            if #available(macOS 26, *) {
              Toggle("磨砂效果", isOn: glass.frosted)
            }
          }
      }
    }
  }
}

struct SidebarFooterStyle: ButtonStyle {
  @State private var hovered = false

  func makeBody(configuration: Configuration) -> some View {
    let fill = configuration.isPressed ? 0.13 : hovered ? 0.07 : 0
    configuration.label
      .font(.system(size: 14))
      .foregroundStyle(.primary.opacity(hovered ? 1 : 0.72))
      .frame(minWidth: 28, minHeight: 28)
      .background(.primary.opacity(fill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      .contentShape(Rectangle())
      .onHover { hovered = $0 }
  }
}

private struct Recents: View {
  let model: Model
  let sessions: Sessions
  @ObservedObject var store: RecentStore
  let selected: UUID?
  let tabs: [Chat]
  let alerts: [UUID: String]
  @Binding var focus: Int
  let newChat: () -> Void
  let chooseFolder: () -> Void
  let willSearch: () -> Void
  let collapse: () -> Void
  let compact: Bool
  @Binding var style: SidebarStyle
  private var attached: Bool { style == .attached }
  private var grouped: Bool { attached && !showSearch && filter == .all }
  @ObservedObject var layout: SidebarLayout
  private var arrangement: ProjectArrangement { layout.value }
  @State private var dragOwner = UUID()
  @State private var dropTarget: Data?
  @State private var searching = false
  @State private var selectRequest = 0
  @State private var revealRequest = 0
  @State private var choice: (query: String, row: HistorySearch.Row)?
  private var preferred: HistorySearch.Row? { choice?.query == store.query ? choice?.row : nil }
  @State private var showSearch = false
  @State private var keys = SidebarKeys()
  @State private var filter = SessionScope.all
  @StateObject private var history = HistoryLookup()
  @AppStorage("Tandem.automaticTitles") private var automaticTitles = true
  @AppStorage("Tandem.search.fullText") private var fullText = true
  @AppStorage("Tandem.search.archived") private var searchArchived = true
  private struct RestoreConfirmation {
    let hit: HistorySearch.Hit
    let query: HistorySearch.Query
    let revision: Int
    let selected: UUID?
  }
  @State private var archivedHit: RestoreConfirmation?
  @State private var searchError: String?
  private var request: HistorySearch.Query? {
    guard showSearch, fullText, filter == .all, let generation = store.searchGeneration else { return nil }
    let query = HistorySearch.Query(store.query, includeArchived: searchArchived, generation: generation)
    return query.text.isEmpty ? nil : query
  }
  private func open(_ hit: HistorySearch.Hit, for request: HistorySearch.Query,
    confirmation: RestoreConfirmation? = nil) {
    guard hit.id != store.archivingID, request == self.request,
      history.contains(hit, for: request), store.searchIsCurrent(request.generation)
    else { return }
    let original = model.chat?.id
    let page = history.revision(for: hit)
    if hit.archived {
      guard let confirmation else {
        archivedHit = RestoreConfirmation(hit: hit, query: request, revision: page, selected: original)
        return
      }
      guard confirmation.revision == page, confirmation.selected == original else { return }
    }
    Task { @MainActor in
      @MainActor func current(afterRestore: Bool = false) -> Bool {
        model.chat?.id == original && request == self.request && hit.id != store.archivingID
          && history.revision(for: hit) == page && (afterRestore || history.contains(hit, for: request))
          && store.searchIsCurrent(request.generation)
      }
      guard current() else { return }
      let row = store.session(for: hit)
      if hit.archived {
        guard !sessions.working else { searchError = "请等待当前会话操作完成。"; return }
        await sessions.apply(.init(engine: .codex, operation: .library), row: row, model: model,
          generation: request.generation)
        // A notification, another selection or a page change can supersede
        // the pending navigation while the restore itself still succeeds.
        guard current(afterRestore: true) else { return }
        if let error = sessions.failure { searchError = error; return }
      }
      // thread/unarchive can return a newer title and directory than
      // the search hit. Use the row published by that confirmed restore.
      var entry = RecentEntry(row)
      if hit.archived, let restored = store.rows.first(where: { $0.id == hit.id }) { entry = restored }
      guard RecentRow.canOpen(entry, in: model) else { searchError = RecentRow.invalidDirectory; return }
      if let local = hit.loaded {
        guard let chat = model.tabs.first(where: { $0.id == local.tab }),
          chat.revision == local.revision, chat.sessionID == hit.id, !chat.ended else { return }
        store.choose(entry, tab: chat)
      } else { store.choose(entry) }
      guard let chat = model.chat, chat.codex, chat.sessionID == hit.id else { return }
      closeSearch()
      if hit.bodyMatch {
        Timeline.find(request.text, in: chat, snippet: hit.snippet) { [weak chat] in
          if let chat, chat === model.chat { searchError = "已打开会话，但在加载的消息中未找到该内容。" }
        }
      }
    }
  }
  @ViewBuilder private func searchPage(_ section: HistoryLookup.Section, _ query: HistorySearch.Query,
    highlight: HistorySearch.Row?) -> some View {
    if let page = history.displayedPage(section) {
      let archived = section.isArchived
      let number = history.number(section)
      if !page.hits.isEmpty || number > 1 || !page.next.isEmpty {
        label(section.label)
        if page.hits.isEmpty {
          Text("本页没有其他匹配项").font(.caption).foregroundStyle(.secondary).padding(.horizontal, 9)
        }
        let excerptTerm = TranscriptLocator.excerptTerm(query.text)
        ForEach(page.hits) { hit in
          Button { open(hit, for: query) } label: {
            VStack(alignment: .leading, spacing: 3) {
              HStack {
                highlighted(hit.title, query: query.text).font(.system(size: 14)).lineLimit(1)
                if hit.loaded != nil {
                  Text("已加载").font(.caption2).foregroundStyle(.secondary).fixedSize()
                }
              }
              highlighted(hit.snippet.isEmpty ? hit.cwd : hit.snippet,
                query: hit.snippet.isEmpty ? query.text : excerptTerm)
                .font(.caption).lineLimit(2).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 9).padding(.vertical, 6).contentShape(Rectangle())
          }.buttonStyle(.plain).disabled(store.archivingID == hit.id)
            .help(archived ? "恢复并打开会话" : "打开会话")
            .searchRow(.history(hit.id, archived: archived), highlight: highlight)
        }
        if number > 1 || !page.next.isEmpty {
          HStack {
            Button("上一页") { history.page(section, forward: false) }.disabled(number == 1)
            Text("第 \(number) 页").foregroundStyle(.secondary)
            Button("下一页") { history.page(section, forward: true) }.disabled(page.next.isEmpty)
          }.buttonStyle(.link).disabled(history.busy).font(.caption).padding(.vertical, 5)
        }
      }
    }
  }
  @ViewBuilder private func historyContent(_ query: HistorySearch.Query, noLocal: Bool,
    highlight: HistorySearch.Row?) -> some View {
    if history.query == query {
      searchPage(.current, query, highlight: highlight)
      if query.includeArchived {
        searchPage(.archived, query, highlight: highlight)
        searchPage(.titles, query, highlight: highlight)
      }
      if history.busy {
        ProgressView("正在搜索历史会话…").controlSize(.small).padding()
      } else if history.failure {
        Button(history.failureMessage) { history.retry(query) }.buttonStyle(.link).padding(.vertical, 12)
      } else if noLocal && !history.hasSearchRows {
        VStack(spacing: 8) {
          Text(store.cursor.isEmpty ? "没有匹配的会话" : "正文和已加载的标题、路径中没有匹配项").foregroundStyle(.secondary)
          Button("清空搜索") { store.query = ""; searching = true }.buttonStyle(.link)
        }.padding(.vertical, 12)
      }
    }
  }
  private func submit(_ target: HistorySearch.Row?) {
    // A refresh can change a selected title, path or status before the
    // next render. Revalidate that row without rescanning the whole list.
    let results = SessionFilter(term: .init(store.query), mode: filter, selected: model.chat?.id,
      alerts: model.alerts, store: store)
    switch target {
    case .local(let id):
      guard let c = model.tabs.first(where: { $0.id == id }), !c.ended else { return }
      let recent = c.codex ? store.rows.first(where: { $0.id == c.sessionID }) : nil
      guard results.matches(recent, c) else { return }
      store.choose(recent ?? RecentEntry(Session(id: c.sessionID, title: c.title, cwd: c.projectDirectory)), tab: c)
      guard model.chat === c else { return }
    case .recent(let id):
      guard let r = store.rows.first(where: { $0.id == id }),
        results.matches(r, model.tabs.first { $0.codex && $0.sessionID == id }) else { return }
      guard RecentRow.canOpen(r, in: model) else { searchError = RecentRow.invalidDirectory; return }
      store.choose(r)
      guard model.chat?.codex == true, model.chat?.sessionID == id else { return }
    case .history(let id, let archived):
      guard let request, id != store.archivingID, let hit = history.displayedPages[archived]?.hits.first(where: { $0.id == id })
      else { return }
      open(hit, for: request)
      return
    case nil: return // Keep editing if there are no results yet.
    }
    closeSearch()
  }
  func beginSearch() {
    model.cancelProjectCheck()
    willSearch()
    model.finishComposition()
    focus = 0
    choice = nil
    if showSearch { selectRequest += 1 }
    showSearch = true
    searching = true
  }
  func closeSearch(restoreFocus: Bool = true) {
    history.stop()
    archivedHit = nil
    searchError = nil
    choice = nil
    store.query = ""
    selectRequest = 0
    searching = false
    showSearch = false
    if restoreFocus { model.focusComposer { !showSearch } }
  }
  @ViewBuilder func label(_ name: String) -> some View {
    Text(name).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
      .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 9).padding(.top, 13)
      .padding(.bottom, 4).accessibilityAddTraits(.isHeader)
  }
  private func sessionList<Content: View>(reveal: SidebarRowID?,
    @ViewBuilder content: @escaping () -> Content) -> some View {
    let target = SidebarReveal(row: reveal, grouped: grouped, request: revealRequest)
    return ScrollViewReader { proxy in
      ScrollView { content() }.scrollIndicators(.hidden)
        // An explicit request also reveals a row when it is already selected.
        .onChange(of: target, initial: true) { _, next in
          if let row = next.row { proxy.scrollTo(row) }
        }
    }
  }
  private func recent(_ entry: RecentEntry, _ c: Chat?, pinned: Bool, highlighted: Bool = false,
    shortcut: Int? = nil) -> RecentRow {
    RecentRow(
      item: entry, query: store.query, generation: store.searchGeneration, isSearchResult: showSearch, chat: c,
      selected: !highlighted && selected != nil && c?.id == selected,
      pinned: pinned,
      unread: store.isUnread(entry.id, tab: c, alerts: alerts),
      store: store, sessions: sessions, model: model, filter: filter, attached: attached, grouped: grouped, shortcut: shortcut
    )
  }
  private func row(_ entry: RecentEntry, _ c: Chat?, id: HistorySearch.Row, highlight: HistorySearch.Row?,
    pinned: Bool = false, shortcut: Int? = nil) -> some View {
    recent(entry, c, pinned: pinned, highlighted: highlight != nil, shortcut: shortcut).equatable()
      // Rebuild the AppKit hit target and its tooltip after a directory move.
      // Keep the outer scroll anchor stable for keyboard navigation.
      .id(SidebarDirectoryID(anchor: SidebarRowID(row: id, pinned: pinned), directory: Data(entry.cwd.utf8)))
      .searchRow(id, highlight: highlight, pinned: pinned)
  }
  @ViewBuilder private func searchField(_ target: @escaping (Int) -> HistorySearch.Row?, generation: Int?) -> some View {
    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
    SessionSearchField(
      prompt: fullText && filter == .all ? (compact ? "搜索会话" : "搜索标题、路径和正文") : "搜索标题或路径",
      // Dismantling the field can deliver a final editing notification
      // after Escape, a conversation switch, or an account change.
      text: Binding(get: { store.query }, set: { value in
        if showSearch, generation == store.searchGeneration { store.query = value }
      }), focused: $searching,
      move: { step in choice = target(step).map { (store.query, $0) } },
      submit: { submit(target(0)) },
      cancel: { closeSearch() }, selectRequest: selectRequest
    ).frame(maxWidth: .infinity).help("用 ↑ ↓ 选择会话，回车打开，Esc 关闭搜索")
    Button { closeSearch() } label: {
      Image(systemName: "xmark.circle.fill").frame(width: 26, height: 28).contentShape(Rectangle())
    }.help("关闭搜索  Esc").accessibilityLabel("关闭搜索")
  }

  private var filterMenu: some View {
    Menu {
      Picker("筛选会话", selection: $filter) {
        ForEach(SessionScope.allCases, id: \.self) { Text($0.rawValue).tag($0) }
      }.pickerStyle(.inline)
    } label: {
      Image(systemName: filter == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
        .foregroundStyle(filter == .all ? Color.secondary : Color.blue).frame(width: 26, height: 28)
    }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("筛选会话 · " + filter.rawValue)
      .accessibilityLabel("筛选会话").accessibilityValue(filter.rawValue)
  }

  private var folderButton: some View {
    Button(action: chooseFolder) {
      Image(systemName: "folder.badge.plus").foregroundStyle(.secondary)
        .frame(width: 32, height: 32).contentShape(Rectangle())
    }.help("选择文件夹新建对话  ⇧⌘N").accessibilityLabel("选择文件夹新建对话")
  }

  private var createButton: some View {
    Button(action: newChat) {
      if attached {
        Image(systemName: "plus").font(.system(size: 16, weight: .medium))
          .frame(width: 30, height: 30).contentShape(Circle())
          .background { ChromeSurface(Circle(), interactive: true) }
      } else {
        HStack(spacing: 10) {
          Image(systemName: "square.and.pencil").frame(width: 17)
          Text("新对话")
          Spacer()
          Text("⌘N").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
        }.padding(.leading, 9).frame(height: 32).contentShape(Rectangle())
      }
    }.help("在主目录新建对话  ⌘N").accessibilityLabel("新对话")
      .contextMenu {
        Toggle("用 Codex 自动命名新对话", isOn: $automaticTitles)
        Text("首轮完成后会额外使用一次模型额度")
      }
  }

  @ViewBuilder private func header(target: @escaping (Int) -> HistorySearch.Row?, generation: Int?) -> some View {
    if attached {
      HStack(spacing: 8) {
        Spacer(minLength: 86)
        createButton
        SidebarToggle(hidden: false, action: collapse, circular: true)
          .frame(width: 30, height: 30)
          .background { ChromeSurface(Circle(), interactive: true) }
      }.padding(.trailing, 5).frame(height: 46).buttonStyle(.plain)
    }
    HStack(spacing: 4) {
      if showSearch {
        searchField(target, generation: generation)
      } else if attached {
        Button(action: beginSearch) {
          HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
            Text("搜索会话").lineLimit(1)
            Spacer(minLength: 0)
            if !compact { Text("⌘K").font(.caption) }
          }.font(.system(size: 13)).foregroundStyle(.secondary)
            .padding(.horizontal, 10).frame(height: 29)
            .background(.primary.opacity(0.055), in: Capsule()).contentShape(Capsule())
        }.help("搜索会话  ⌘K").accessibilityLabel("搜索会话")
        filterMenu
        folderButton
      } else {
        Image(systemName: "square.3.layers.3d").symbolVariant(.fill).symbolRenderingMode(.monochrome)
          .font(.system(size: 20, weight: .semibold)).foregroundStyle(.blue)
          .accessibilityHidden(true).padding(.trailing, 4)
        if !compact {
          Text("Tandem").font(.system(size: 20, weight: .bold))
            .foregroundStyle(.primary).lineLimit(1).minimumScaleFactor(0.80)
        }
        Spacer()
        filterMenu
        Button(action: beginSearch) {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary).frame(width: 26, height: 28).contentShape(
            Rectangle())
        }.help("搜索会话  ⌘K").accessibilityLabel("搜索会话")
      }
      if !attached { SidebarToggle(hidden: false, action: collapse) }
    }.buttonStyle(.plain).font(.system(size: 14)).padding(.horizontal, attached ? 2 : 9).frame(height: 32)
    if !attached {
      HStack(spacing: 4) {
        createButton
        folderButton
      }.buttonStyle(.plain).font(.system(size: 15))
    }
  }

  private func changeLayout(_ edit: (inout ProjectArrangement) -> Void) {
    layout.change(store.projectLayoutKey, edit)
  }

  private func projectHeader(_ group: SidebarProject, ids: [Data]) -> some View {
    let closed = arrangement.folded.contains(group.id)
    let index = ids.firstIndex(of: group.id) ?? 0
    let owner = dragOwner
    func move(to position: Int) {
      guard owner == dragOwner, ids.indices.contains(position) else { return }
      changeLayout { _ = $0.move(group.id, to: ids[position], in: ids) }
    }
    return Button {
      changeLayout { $0.toggle(group.id) }
    } label: {
      HStack(spacing: 6) {
        Text(verbatim: group.title).lineLimit(1).truncationMode(.middle)
        Spacer(minLength: 4)
        if closed { Text(group.items.count.formatted()).monospacedDigit() }
        Image(systemName: closed ? "chevron.right" : "chevron.down").font(.system(size: 10, weight: .semibold))
      }.font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
        .padding(.horizontal, 9).frame(height: 26).contentShape(Rectangle())
    }.buttonStyle(.plain).padding(.top, 8)
      .accessibilityAddTraits(.isHeader).accessibilityValue(closed ? "已折叠" : "已展开")
      .accessibilityLabel(Text(verbatim: group.title))
      .accessibilityActions {
        if index > 0 { Button("上移") { move(to: index - 1) } }
        if index + 1 < ids.count { Button("下移") { move(to: index + 1) } }
      }
      .help(group.path.isEmpty ? group.title : group.path)
      .contextMenu {
        Button("移到最上方") { move(to: 0) }.disabled(index == 0)
        Button("上移") { move(to: index - 1) }.disabled(index == 0)
        Button("下移") { move(to: index + 1) }.disabled(index + 1 >= ids.count)
        Divider()
        Button("恢复按最近活跃排序") { changeLayout { $0.order = [] } }.disabled(arrangement.order.isEmpty)
        Button("展开所有项目") { changeLayout { $0.folded = [] } }.disabled(arrangement.folded.isEmpty)
      }
      .draggable(ProjectDrag(owner: owner, id: group.id)) {
        Text(verbatim: group.title).lineLimit(1).frame(maxWidth: 220).padding(8)
      }
      .background {
        if dropTarget == group.id { RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.14)) }
      }
      .dropDestination(for: ProjectDrag.self) { items, _ in
        defer { dropTarget = nil }
        guard grouped, items.count == 1, let item = items.first, item.owner == dragOwner,
          owner == dragOwner, ids.contains(item.id), item.id != group.id else { return false }
        changeLayout { _ = $0.move(item.id, to: group.id, in: ids) }
        return true
      } isTargeted: { over in
        if over { dropTarget = group.id }
        else if dropTarget == group.id { dropTarget = nil }
      }
  }

  private func matchingRows(_ tabs: [Chat], selected: UUID?, alerts: [UUID: String]) -> (
    local: [Chat], pinned: [RecentEntry], recents: [RecentEntry], opened: [String: Chat],
    results: HistorySearch.Navigation?
  ) {
    let index = Dictionary(store.rows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    let opened = Dictionary(
      tabs.filter { $0.codex && !$0.sessionID.isEmpty }.map { ($0.sessionID, $0) },
      uniquingKeysWith: { a, _ in a })
    let scope = SessionFilter(term: .init(store.query), mode: filter, selected: selected, alerts: alerts, store: store)
    func match(_ entry: RecentEntry) -> RecentEntry? {
      let tab = opened[entry.id]
      guard scope.matches(entry, tab) else { return nil }
      return RecentRow.displayed(entry, in: tab)
    }
    let pinned = store.pins.compactMap { index[$0].flatMap(match) }
    let pinnedIDs = Set(store.pins)
    let recents = store.rows.compactMap { pinnedIDs.contains($0.id) ? nil : match($0) }
    let local = tabs.filter { c in
      (!c.codex || c.sessionID.isEmpty || index[c.sessionID] == nil)
        && scope.matches(nil, c)
    }
    let results = showSearch ? HistorySearch.Navigation(
      local: local.map(\.id), recent: pinned.map(\.id) + recents.map(\.id),
      pages: request != nil && history.query == request ? history.displayedPages : [:],
      archiving: store.archivingID, opened: opened.mapValues(\.id)) : nil
    return (local, pinned, recents, opened, results)
  }
  var body: some View {
    let resultQuery = store.query
    let generation = store.searchGeneration
    let (local, pinned, recents, opened, results) = matchingRows(tabs, selected: selected, alerts: alerts)
    let highlight = searching ? results?.target(preferred) : nil
    func titleID(_ id: String) -> HistorySearch.Row {
      .title(id, tab: showSearch ? opened[id]?.id : nil)
    }
    func reveal() -> HistorySearch.Row? {
      if showSearch { return highlight }
      guard let selected else { return nil }
      if local.contains(where: { $0.id == selected }) { return .local(selected) }
      guard let tab = tabs.first(where: { $0.id == selected }), opened[tab.sessionID] === tab,
        pinned.contains(where: { $0.id == tab.sessionID }) || recents.contains(where: { $0.id == tab.sessionID })
      else { return nil }
      return titleID(tab.sessionID)
    }
    // The field editor may deliver ↓ or Return immediately after pasting,
    // before SwiftUI updates its rows. Reuse the same filtering and order,
    // excluding any body results that belong to the previous query.
    func target(step: Int) -> HistorySearch.Row? {
      guard showSearch, generation == store.searchGeneration else { return nil }
      let options = SourceText.identical(store.query, resultQuery) ? results :
        matchingRows(model.tabs, selected: model.chat?.id, alerts: model.alerts).results
      return options?.target(preferred, step: step)
    }
    let groups = grouped ? arrangement.arrange(SidebarProject.groups(local: local, recents: recents, opened: opened)) : []
    let groupIDs = groups.map(\.id)
    func shortcuts() -> [SidebarKeys.Target] {
      var targets = [SidebarKeys.Target]()
      func add(_ entry: RecentEntry, _ tab: Chat?, _ id: HistorySearch.Row, pinned: Bool = false) {
        guard SidebarKeys.eligible(tab, in: model), tab != nil || RecentRow.canOpen(entry, in: model) else { return }
        targets.append(.init(id: id, row: recent(entry, tab, pinned: pinned)))
      }
      if !grouped {
        for c in local {
          add(RecentEntry(Session(id: c.sessionID, title: c.title, cwd: c.projectDirectory)), c, .local(c.id))
          if targets.count == 9 { return targets }
        }
      }
      for r in pinned {
        add(r, opened[r.id], .recent(r.id), pinned: true)
        if targets.count == 9 { return targets }
      }
      if grouped {
        for group in groups where !arrangement.folded.contains(group.id) {
          for item in group.items {
            add(item.entry, item.tab, item.id)
            if targets.count == 9 { return targets }
          }
        }
      } else {
        for r in recents {
          add(r, opened[r.id], .recent(r.id))
          if targets.count == 9 { return targets }
        }
      }
      return targets
    }
    #if LEGACY_WORKSPACE
      let targets: [SidebarKeys.Target]? = nil
    #else
      let targets = showSearch || model.workspaceWindow == nil ? nil : shortcuts()
    #endif
    func number(_ id: HistorySearch.Row) -> Int? { targets?.firstIndex { $0.id == id }.map { $0 + 1 } }
    let project = grouped ? tabs.first(where: { $0.id == selected }).map { SidebarProject.key($0.projectDirectory) } : nil
    let anchor = reveal().flatMap { target -> SidebarRowID? in
      let isPin = pinned.contains { titleID($0.id) == target }
      if !isPin, let project, arrangement.folded.contains(project) { return nil }
      return SidebarRowID(row: target, pinned: isPin)
    }
    return VStack(spacing: 5) {
      header(target: target, generation: generation)
      if !showSearch, let target = WaitingChats.next(tabs, selected: selected, archiving: store.archivingID) {
        Button {
          guard let tab = model.tabs.first(where: { $0.id == target.id }),
            WaitingChats.eligible(tab, archiving: store.archivingID), store.openNotice(tab.id) else { return }
          filter = .all
          changeLayout { $0.folded.remove(SidebarProject.key(tab.projectDirectory)) }
          revealRequest &+= 1
        } label: {
          HStack(spacing: 7) {
            Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
            Text("待回应").fontWeight(.medium)
            Text("\(target.count)").monospacedDigit().foregroundStyle(.secondary)
            Spacer()
            Text(target.count > 1 ? "下一条" : "查看").foregroundStyle(.secondary)
            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
          }.padding(.horizontal, 10).frame(height: 30)
            .background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 9)).contentShape(Rectangle())
        }
        .buttonStyle(.plain).font(.callout).help("前往待审批或待回答的会话")
        .accessibilityIdentifier("sessions.nextRequest")
      }
      if filter != .all {
        HStack(spacing: 6) {
          Label(filter.rawValue, systemImage: "line.3.horizontal.decrease.circle.fill")
            .foregroundStyle(Color.accentColor)
          Spacer()
          Button("取消筛选") {
            filter = .all
            if showSearch { searching = true }
          }.buttonStyle(.link)
        }.font(.callout).padding(.horizontal, 9).padding(.vertical, 3)
      }
      sessionList(reveal: anchor) {
        LazyVStack(spacing: 1) {
          if !grouped && !local.isEmpty {
            label("工作中")
            ForEach(local) { c in
              row(RecentEntry(Session(id: c.sessionID, title: c.title, cwd: c.projectDirectory)), c,
                id: .local(c.id), highlight: highlight, shortcut: number(.local(c.id)))
            }
          }
          if !pinned.isEmpty {
            label("置顶")
            ForEach(pinned) { r in
              row(r, opened[r.id], id: titleID(r.id), highlight: highlight, pinned: true, shortcut: number(titleID(r.id)))
            }
          }
          if grouped {
            ForEach(groups) { group in
              Section {
                if !arrangement.folded.contains(group.id) {
                  ForEach(group.items) { item in
                    row(item.entry, item.tab, id: item.id, highlight: nil, shortcut: number(item.id))
                  }
                }
              } header: { projectHeader(group, ids: groupIDs) }
            }
          } else {
            if store.query.isEmpty {
              if filter == .all || !recents.isEmpty { label("最近活跃") }
            } else if !recents.isEmpty {
              label("匹配的最近会话 · \(recents.count)")
            }
            ForEach(recents) { r in
              row(r, opened[r.id], id: titleID(r.id), highlight: highlight, shortcut: number(titleID(r.id)))
            }
          }
          if let request {
            // thread/search only covers message text. Keep metadata pages
            // accessible for renamed sessions and older project paths.
            if !store.cursor.isEmpty {
              Button("加载更多标题和路径") { store.refresh(more: true) }
                .buttonStyle(.link).disabled(store.loading).padding(8)
            }
            historyContent(request, noLocal: recents.isEmpty && pinned.isEmpty && local.isEmpty,
              highlight: highlight)
          } else if recents.isEmpty && pinned.isEmpty && local.isEmpty {
            if store.loading {
              ProgressView().controlSize(.small).accessibilityLabel("正在加载会话").padding()
            } else {
              VStack(spacing: 8) {
                if !store.query.isEmpty {
                  Text(store.cursor.isEmpty ? "没有匹配的会话" : "已加载的会话中没有匹配项")
                  Button("清空搜索") {
                    store.query = ""
                    searching = true
                  }.buttonStyle(.link)
                } else {
                  Text(filter.emptyMessage)
                }
              }.foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.vertical, 12)
            }
          }
          if request == nil && !store.cursor.isEmpty {
            Button("加载更多") { store.refresh(more: true) }.buttonStyle(.plain).disabled(store.loading)
              .padding(8)
          }
        }
      }
      if let failure = store.failure ?? model.errors[.codex] {
        Button {
          model.errors[.codex] = nil
          store.restart()
        } label: {
          Label(failure, systemImage: "arrow.clockwise").lineLimit(2)
        }
        .buttonStyle(.plain).font(.caption).foregroundStyle(.orange)
      }
      SidebarFooter(meter: model.meter, store: store, sessions: sessions, style: $style)
    }.padding(.horizontal, 10).padding(.top, attached ? 0 : 14).padding(.bottom, 12)
      .environmentObject(keys)
      .onChange(of: targets, initial: true) { _, rows in keys.update(rows, in: model) }
      .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)
        .merge(with: NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification),
          NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification))) { _ in keys.syncModifiers() }
      .onDisappear { keys.stop() }
      .onChange(of: selected) { _, _ in
        if let project { changeLayout { $0.folded.remove(project) } }
      }
      .onChange(of: grouped) { _, showing in
        if showing, let project { changeLayout { $0.folded.remove(project) } }
      }
      .onChange(of: store.projectLayoutKey, initial: true) { _, key in
        layout.restore(key)
        dragOwner = UUID()
        dropTarget = nil
      }
      .onChange(of: store.query) { _, query in if choice?.query != query { choice = nil } }
      .onReceive(store.cancelSearch) { _ in
        if showSearch { closeSearch(restoreFocus: false) }
      }
      .onReceive(store.archiveChanged) { change in
        history.archiveChanged(change.id, archived: change.archived)
        if archivedHit?.hit.id == change.id { archivedHit = nil }
      }
      .onChange(of: request, initial: true) { _, next in
        archivedHit = nil
        history.start(next, in: store)
      }
      .onDisappear { history.stop() }
      .alert("恢复此会话？", isPresented: Binding(
        get: { archivedHit != nil }, set: { if !$0 { archivedHit = nil } }
      ), presenting: archivedHit) { target in
        Button("取消", role: .cancel) {}
        Button("恢复并打开") { open(target.hit, for: target.query, confirmation: target) }
      } message: { target in Text(verbatim: target.hit.title) }
      .alert("历史搜索", isPresented: Binding(
        get: { searchError != nil }, set: { if !$0 { searchError = nil } }
      )) { Button("好") { searchError = nil } } message: { Text(searchError ?? "") }
      .onChange(of: focus) { _, _ in if focus > 0 { beginSearch() } }
      .onAppear { if focus > 0 || !store.query.isEmpty { beginSearch() } }
  }
}
private extension Model {
  func cancelProjectCheck() {
    #if !LEGACY_PROJECT_CHECK
      projectCheck.cancel()
    #endif
  }
  func beginConversation(in path: String, store: RecentStore) {
    #if LEGACY_PROJECT_CHECK
      var directory: ObjCBool = false
      let available = RecentRow.validDirectory(path)
        && FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
      finishOpening(path, available: available, store: store)
    #else
      let generation = store.searchGeneration, query = store.query
      let draft = chat?.draft ?? "", photos = chat?.photos.map(\.id)
      projectCheck.start(path) { [weak self, weak store] available in
        guard let self, let store, generation == store.searchGeneration,
          SourceText.identical(query, store.query), SourceText.identical(draft, self.chat?.draft ?? ""),
          self.chat?.photos.map(\.id) == photos, !self.workspaceSuspended,
          let window = self.inputWindow, window.isVisible, !window.isMiniaturized,
          window.attachedSheet == nil, NSApp.modalWindow == nil,
          NSApp.keyWindow == nil || NSApp.keyWindow === window else { return }
        self.finishOpening(path, available: available, store: store)
      }
    #endif
  }
  func finishOpening(_ path: String, available: Bool, store: RecentStore) {
    guard available else {
      let alert = NSAlert()
      alert.messageText = "无法打开工作目录"
      alert.informativeText = path
      alert.runModal()
      return
    }
    finishComposition()
    store.endSearch()
    store.check(active: false)
    newChat(in: path)
    focusComposer()
  }

  private var inputWindow: NSWindow? {
    #if !LEGACY_WORKSPACE
      if let workspaceWindow { return workspaceWindow }
    #endif
    return NSApp.keyWindow
  }
  func finishComposition() {
    (inputWindow?.firstResponder as? MessageView)?.finishComposition()
  }
}

extension Model {
  func focusComposer(when allowed: @escaping @MainActor () -> Bool = { true }) {
    guard let chat else { return }
    let owner = inputWindow
    // Let the search field resign first. A different window, sheet or new
    // marked range can own the keyboard by the time this callback runs.
    DispatchQueue.main.async {
      guard self.chat === chat, !chat.ended, allowed() else { return }
      // A newly activated standalone host may not yet have a key window.
      for window in owner.map({ [$0] }) ?? NSApp.windows {
        guard window.isVisible, !window.isMiniaturized, window.attachedSheet == nil,
          NSApp.keyWindow == nil || NSApp.keyWindow === window,
          (window.firstResponder as? NSTextView)?.hasMarkedText() != true,
          let root = window.contentView else { continue }
        if MessageView.focus(chat, in: root) { break }
      }
    }
  }
}

// Observe every selection, including multiple commands in one SwiftUI
// transaction. View-level onChange can coalesce A → B → C into A → C.
@MainActor private final class DeskNavigation {
  private(set) var history = ConversationHistory()
  private var observers = Set<AnyCancellable>()

  func start(_ model: Model, store: RecentStore) {
    guard observers.isEmpty else { return }
    #if !LEGACY_PROJECT_TABS
      if !model.previousLoginTabs.isEmpty {
        history.resetAccount(excluding: model.previousLoginTabs)
      }
      func available(_ tab: Chat, _ store: RecentStore) -> Bool {
        !tab.ended && (!tab.codex || tab.sessionID != store.archivingID)
      }
      model.adjacentTab = { [weak self, weak model, weak store] forward in
        guard let self, !self.observers.isEmpty, let model, let store else { return nil }
        let selected = model.chat
        let open = model.tabs.filter { $0 === selected || available($0, store) }
        guard let id = self.history.adjacent(to: selected?.id, in: open.map(\.id), forward: forward)
        else { return nil }
        return open.first { $0.id == id }
      }
      #if !LEGACY_NUMBERED_TABS
        model.numberedTab = { [weak self, weak model, weak store] number in
          guard let self, !self.observers.isEmpty, let model, let store else { return nil }
          let open = model.tabs.filter { available($0, store) }
          guard let id = self.history.numbered(number, in: open.map(\.id)) else { return nil }
          return open.first { $0.id == id }
        }
      #endif
    #endif
    store.accountDidChange.sink { [weak self, weak model, weak store] _ in
      guard let self, let model else { return }
      model.cancelProjectCheck()
      // The currently displayed tab and its draft belong to the old login.
      // Leave them untouched, but don't seed the new Back stack with it.
      let retained = Set(model.tabs.filter { $0.codex }.map(\.id))
      #if !LEGACY_PROJECT_TABS
        model.previousLoginTabs = retained
      #endif
      self.history.resetAccount(excluding: retained)
      self.updateMenu(model)
      store?.endSearch()
    }.store(in: &observers)
    // A new subscription immediately replays the current chat. This is
    // not an explicit selection of a page left open across a login.
    history.visit(model.chat?.id, restoring: true)
    updateMenu(model)
    model.$chat.dropFirst().sink { [weak self, weak model] chat in
      guard let self, let model else { return }
      self.history.visit(chat?.id)
      self.updateMenu(model)
    }.store(in: &observers)
    model.$tabs.sink { [weak self, weak model] tabs in
      guard let self, let model else { return }
      let open = Set(tabs.map(\.id))
      self.history.retain(open)
      #if !LEGACY_PROJECT_TABS
        model.previousLoginTabs.formIntersection(open)
      #endif
      self.updateMenu(model)
    }.store(in: &observers)
  }
  func stop() { observers.removeAll() }
  private func updateMenu(_ model: Model) {
    #if !LEGACY_NAVIGATION
      model.canGoBack = history.canGoBack
      model.canGoForward = history.canGoForward
    #endif
  }
  func move(forward: Bool, model: Model, store: RecentStore) {
    guard var proposed = history.moving(forward: forward), let id = proposed.current,
      let c = model.tabs.first(where: { $0.id == id }), select(c, model: model, store: store)
    else { return }
    // choose can discard an empty preview while selecting the new tab.
    proposed.retain(Set(model.tabs.map(\.id)))
    history = proposed
    updateMenu(model)
  }
  @discardableResult func select(_ c: Chat, model: Model, store: RecentStore) -> Bool {
    guard !c.ended, !c.codex || c.sessionID != store.archivingID else { return false }
    model.finishComposition()
    store.choose(RecentEntry(Session(id: c.sessionID, title: c.title, cwd: c.projectDirectory)), tab: c)
    guard model.chat === c else { return false }
    store.endSearch()
    model.focusComposer()
    return true
  }
}

// The shelf keeps several hosting views mounted. Only the selected page presents
// notices, and only the pill subscribes to timer, hover and window events.
struct ReplyNotices: View {
  let model: Model
  let store: RecentStore
  let page: UUID?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var group: [RecentStore.Notice] = []

  var body: some View {
    ZStack {
      if let first = group.first {
        NoticePill(store: store, first: first, group: group, current: page)
          .transition(reduceMotion ? .opacity : .offset(y: 8).combined(with: .opacity))
      }
    }
    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: group.isEmpty)
    .onReceive(model.$chat.map { $0?.id }.removeDuplicates().combineLatest(store.$notices)) { id, notes in
      let next = id == page ? RecentStore.noticeGroup(notes) : []
      if next.map(\.id) != group.map(\.id) { group = next }
    }
  }
}

struct NoticeTimer {
  private(set) var remaining: Duration = .seconds(8)
  private(set) var deadline: ContinuousClock.Instant?

  mutating func update(paused: Bool, at now: ContinuousClock.Instant = .now) {
    if paused, let deadline {
      remaining = max(.zero, now.duration(to: deadline))
      self.deadline = nil
    } else if !paused && deadline == nil {
      deadline = now.advanced(by: remaining)
    }
  }
}

private struct NoticePill: View {
  let store: RecentStore
  let first: RecentStore.Notice
  let group: [RecentStore.Notice]
  let current: UUID?
  @State private var inside = false
  @State private var foreground = false
  @State private var tracking = false
  @State private var timer = NoticeTimer()
  private var paused: Bool { inside || !foreground || tracking }
  private var done: Bool { first.result.status == "completed" }
  private var label: String { done ? "回复完成" : first.result.label }
  private var title: String { first.title.isEmpty ? "新对话" : first.title }
  private static let focusChanges = Publishers.MergeMany([
    NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
    NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
    NSApplication.didUnhideNotification, NSWindow.didDeminiaturizeNotification,
  ].map { NotificationCenter.default.publisher(for: $0) })
    .map { @Sendable _ in () }.receive(on: DispatchQueue.main)

  var body: some View {
    HStack(spacing: 6) {
      Button { store.openNotice(first.chatID) } label: {
        HStack(spacing: 7) {
          Image(systemName: done ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(done ? Color.green : Color.orange)
          if first.chatID != current {
            Text(verbatim: title).fontWeight(.semibold).lineLimit(1)
              .truncationMode(.middle)
          }
          Text(label).lineLimit(1).fixedSize()
        }.frame(height: 34).contentShape(Rectangle())
      }
      .help("查看「\(title)」").accessibilityIdentifier("notice.open")
      if group.count > 1 {
        Menu {
          ForEach(group.dropFirst()) { note in
            Button { store.openNotice(note.chatID) } label: {
              Text(verbatim: note.title.isEmpty ? "新对话" : note.title)
            }
          }
        } label: {
          Text("+\(group.count - 1)").monospacedDigit().fontWeight(.medium)
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .padding(.horizontal, 6).frame(height: 22).background(.primary.opacity(0.08), in: Capsule())
        .help("查看其他已完成的会话").accessibilityLabel("还有 \(group.count - 1) 个会话已完成")
        .accessibilityIdentifier("notice.more")
      }
      Button { store.dismissNotices(group) } label: {
        Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
          .foregroundStyle(.secondary).frame(width: 26, height: 30).contentShape(Rectangle())
      }.help("关闭提示").accessibilityLabel("关闭提示").accessibilityIdentifier("notice.close")
    }
    .buttonStyle(.plain).font(.system(size: 13, weight: .medium))
    .padding(.leading, 12).padding(.trailing, 5).padding(.vertical, 2)
    .background {
      Capsule().fill(Color(nsColor: .textBackgroundColor).opacity(0.78)).padding(1)
      ChromeSurface(Capsule()).shadow(color: .black.opacity(0.10), radius: 7, y: 2)
      Capsule().strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
    }
    .background(HoverRegion(inside: $inside, identifier: "notice.pill"))
    .frame(maxWidth: 334)
    .onAppear { foreground = store.workspaceIsFront }
    .onReceive(Self.focusChanges) { foreground = store.workspaceIsFront }
    .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in tracking = true }
    .onReceive(NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification)) { _ in tracking = false }
    .onChange(of: group.map(\.id), initial: true) { _, _ in
      timer = NoticeTimer()
      timer.update(paused: paused)
    }
    .onChange(of: paused) { _, value in timer.update(paused: value) }
    .task(id: timer.deadline) {
      guard let deadline = timer.deadline else { return }
      do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
      guard !Task.isCancelled, !paused, timer.deadline == deadline else { return }
      store.dismissNotices(group)
    }
  }
}

struct Desk: View {
  @ObservedObject var model: Model
  @StateObject private var sessions = Sessions()
  @StateObject private var store: RecentStore
  @StateObject private var projectLayout: SidebarLayout
  init(model: Model, index: RecentStore? = nil, projectLayout: SidebarLayout? = nil) {
    self.model = model
    _store = StateObject(wrappedValue: index ?? RecentStore())
    _projectLayout = StateObject(wrappedValue: projectLayout ?? SidebarLayout())
  }
  @AppStorage(SidebarStyle.key) private var sidebarStyle = SidebarStyle.attached
  @AppStorage("Tandem.recents.width") private var width = 290.0
  @AppStorage("Tandem.recents.visibility") private var visibility = 0
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var base: Double?
  @State private var search = 0
  @State private var navigation = DeskNavigation()
  #if !LEGACY_CHAT_FIND
    @State private var finder: ChatFinder?
    private func findInChat(_ direction: Int = 0) {
      guard let chat = model.chat, !chat.ended, !chat.codex || chat.sessionID != store.archivingID else { return }
      if direction != 0, (model.workspaceWindow?.firstResponder as? NSTextView)?.hasMarkedText() == true {
        return
      }
      model.cancelProjectCheck()
      model.finishComposition()
      store.endSearch()
      let selection = (model.workspaceWindow?.firstResponder as? SelectionView).flatMap {
        Timeline.findSelection($0, in: chat)
      }
      if let finder, finder.chat === chat {
        if direction == 0, let selection { finder.useSelection(selection) }
        else if direction == 0 { finder.refocus() }
        else { finder.move(direction) }
      } else {
        finder?.stop()
        let next = ChatFinder(chat, model: model)
        finder = next
        if let selection { next.useSelection(selection, step: direction) }
      }
    }
  #endif
  private func dismissFind() {
    #if !LEGACY_CHAT_FIND
      finder?.stop()
      finder = nil
    #endif
  }
  #if !LEGACY_FOLDER_OPEN
    private func openIncomingFolders() async {
      guard let request = model.incomingFolders else { return }
      // A selected folder can be on a slow external or network volume.
      guard let folders = try? await readProject({ ProjectFolders(request.urls) }),
        !Task.isCancelled, model.incomingFolders?.id == request.id,
        model.workspaceWindow?.attachedSheet == nil else { return }
      model.incomingFolders = nil
      if !folders.paths.isEmpty {
        let select = model.chat?.id == request.selection && !model.workspaceSuspended
        if select {
          model.finishComposition()
          dismissFind()
          store.endSearch()
        }
        store.check(active: false)
        model.newChats(in: folders.paths, selectFirst: select)
        if select { model.focusComposer() }
      }
      if folders.rejected > 0 {
        let alert = NSAlert()
        alert.messageText = "有 \(folders.rejected) 项无法作为工作目录打开"
        alert.informativeText = "请选择本机可访问的文件夹。"
        alert.runModal()
      }
    }
  #endif
  private var showingFind: Bool {
    #if LEGACY_CHAT_FIND
      false
    #else
      finder != nil && finder?.chat === model.chat
    #endif
  }
  // Older hot-reload hosts and the standalone sidebar harness have no
  // native navigation menu. Avoid registering each shortcut twice.
  private var useNavigationShortcuts: Bool {
    #if LEGACY_NAVIGATION || LEGACY_WORKSPACE
      true
    #else
      model.workspaceWindow == nil
    #endif
  }
  // SwiftUI can dispatch a key equivalent directly, without asking
  // the app menu. Check the actual window at key time.
  private var acceptsShortcut: Bool {
    guard NSApp.modalWindow == nil else { return false }
    if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.isFieldEditor && editor.hasMarkedText() {
      return false
    }
    #if !LEGACY_WORKSPACE
      if let window = model.workspaceWindow {
        return window.attachedSheet == nil && (NSApp.keyWindow == nil || NSApp.keyWindow === window)
      }
    #endif
    return NSApp.keyWindow?.attachedSheet == nil
  }
  func navigate(_ forward: Bool) {
    navigation.move(forward: forward, model: model, store: store)
  }
  func newChat() {
    model.beginConversation(in: NSHomeDirectory(), store: store)
  }
  func chooseFolder() {
    model.cancelProjectCheck()
    let panel = NSOpenPanel()
    panel.title = "选择新对话的工作目录"
    panel.prompt = "新建对话"
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    if let cwd = model.chat?.projectDirectory, cwd.hasPrefix("/") {
      panel.directoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
    }
    if panel.runModal() == .OK, let url = panel.url {
      model.beginConversation(in: url.path, store: store)
    }
  }
  func searchConversations() {
    model.cancelProjectCheck()
    dismissFind()
    visibility = 1
    search += 1
  }
  private func welcome(hidden: Bool) -> some View {
    let latest = store.rows.first { $0.id != store.archivingID && !$0.id.isEmpty }
    let hasSessions = latest != nil || !model.tabs.isEmpty
    return VStack(spacing: 16) {
      Image(systemName: "bubble.left.and.text.bubble.right").font(.system(size: 28))
        .foregroundStyle(.secondary).accessibilityHidden(true)
      Text(hasSessions ? "继续最近的对话" : "开始新对话")
        .font(.title2.weight(.medium)).accessibilityAddTraits(.isHeader)
      if let latest {
        Button {
          store.choose(latest)
        } label: {
          HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
              Text(verbatim: latest.title).font(.body.weight(.medium)).lineLimit(1)
              if !latest.cwd.isEmpty {
                let folder = URL(fileURLWithPath: latest.cwd, isDirectory: true).lastPathComponent
                Label(latest.cwd == NSHomeDirectory() ? "~" : folder, systemImage: "folder")
                  .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
              }
            }
            Spacer(minLength: 0)
            Image(systemName: "arrow.right").foregroundStyle(Color.accentColor)
          }.padding(.horizontal, 14).padding(.vertical, 10)
            .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).frame(maxWidth: 320)
          .help(latest.title + "\n" + latest.cwd)
      } else if store.loading {
        HStack {
          ProgressView().controlSize(.small)
          Text("正在读取最近会话…").foregroundStyle(.secondary)
        }
      } else if !hasSessions {
        Text("新对话会在你的主目录（~）中打开。").foregroundStyle(.secondary)
      }
      HStack {
        if hasSessions {
          Button("搜索会话  ⌘K") {
            visibility = 1
            search += 1
          }
        }
        Button("新对话  ⌘N") { newChat() }.buttonStyle(.borderedProminent)
      }
      if hidden, let failure = store.failure ?? model.errors[.codex] {
        Text(failure).font(.callout).foregroundStyle(.secondary)
          .lineLimit(2).multilineTextAlignment(.center).help(failure)
        Button("重试加载会话") {
          model.errors[.codex] = nil
          store.restart()
        }
      }
    }.frame(maxWidth: .infinity, maxHeight: .infinity)
  }
  private var sidebarMotion: Animation? { reduceMotion ? nil : .easeOut(duration: 0.18) }
  private func sidebar<Content: View>(hidden: Bool, width: CGFloat, @ViewBuilder content: () -> Content) -> some View {
    // Only the panel moves. Give the transcript and editor their final
    // width immediately so neither relayouts on every animation frame.
    ZStack(alignment: .leading) {
      if !hidden { content().transition(.offset(x: -18).combined(with: .opacity)) }
    }
    .animation(sidebarMotion, value: hidden)
    .frame(width: hidden ? 0 : width, alignment: .leading)
    .allowsHitTesting(!hidden).zIndex(1)
  }
  var body: some View {
    GeometryReader { geo in
      let hidden = visibility == 0 ? geo.size.width < 940 : visibility < 0
      let side = min(width, max(216, geo.size.width - 540))
      let attached = sidebarStyle == .attached
      HStack(spacing: 0) {
        sidebar(hidden: hidden, width: side) {
          Recents(
            model: model, sessions: sessions, store: store, selected: model.chat?.id,
            tabs: model.tabs, alerts: model.alerts, focus: $search, newChat: newChat, chooseFolder: chooseFolder,
            willSearch: dismissFind, collapse: { visibility = -1 }, compact: side < 254, style: $sidebarStyle,
            layout: projectLayout
          )
          .frame(width: attached ? side : side - 20)
          .frame(maxHeight: .infinity)
          .foregroundStyle(Color(nsColor: .labelColor).opacity(attached ? 1 : 0.88))
          .background {
            if attached {
              SidebarBackground()
            } else {
              ChromeSurface(RoundedRectangle(cornerRadius: 24, style: .continuous))
            }
          }
          .overlay(alignment: .trailing) {
            if attached { Color.primary.opacity(0.12).frame(width: 0.5).allowsHitTesting(false) }
          }
          .padding(.horizontal, attached ? 0 : 10).padding(.top, attached ? 0 : 38).padding(.bottom, attached ? 0 : 10)
          .overlay(alignment: .trailing) {
            Color.clear.frame(width: 8).contentShape(Rectangle())
              .onHover { inside in
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
              }
              .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { v in
                  if base == nil { base = width }
                  width = min(340, max(216, (base ?? width) + v.translation.width))
                }.onEnded { _ in base = nil })
          }
        }
        VStack(spacing: 0) {
          if let chat = model.chat {
            ConversationShelf(model: model, selected: chat, collapsed: hidden, finding: showingFind,
              notices: ReplyNotices(model: model, store: store, page: chat.id))
              .environment(\.tandemListSync, store.lastSync == .distantPast ? nil : store.lastSync)
              .overlay(alignment: .topTrailing) {
                #if !LEGACY_CHAT_FIND
                  if let finder, finder.chat === chat {
                    ChatFindBar(finder: finder, chat: chat) {
                      dismissFind()
                      model.focusComposer { self.finder == nil }
                    }
                    .id(chat.id).padding(.top, 52).padding(.trailing, 16)
                  }
                #endif
              }
              .disabled(chat.codex && store.archivingID == chat.sessionID)
              .overlay(alignment: .top) {
                if chat.codex && store.archivingID == chat.sessionID {
                  Text("正在归档…").font(.callout).padding(8).background { ChromeSurface(Capsule()) }
                    .padding(.top, 48)
                }
              }
          } else {
            welcome(hidden: hidden)
              .overlay(alignment: .bottom) {
                ReplyNotices(model: model, store: store, page: nil).padding(.bottom, 20)
              }
          }
          WorkspaceStatus(model: model)
        }
      }.background {
        // A continuous window canvas avoids a vertical edge behind the floating panel.
        ZStack {
          Color(nsColor: .textBackgroundColor)
          if !attached || hidden {
            RadialGradient(colors: [.blue.opacity(hidden ? 0.08 : 0.22), .clear],
              center: .topLeading, startRadius: 0, endRadius: 470)
            RadialGradient(colors: [.cyan.opacity(hidden ? 0.04 : 0.13), .clear],
              center: .bottomLeading, startRadius: 0, endRadius: 430)
            RadialGradient(colors: [.indigo.opacity(0.10), .clear],
              center: .topTrailing, startRadius: 0, endRadius: 340)
          }
        }.allowsHitTesting(false)
      }.overlay(alignment: .topLeading) {
        ZStack {
          if hidden {
            SidebarToggle(hidden: true) { visibility = 1 }
              .background { ChromeSurface(Circle(), interactive: true) }
              .padding(.leading, 90).padding(.top, 8)
              .transition(.offset(x: -8).combined(with: .opacity))
          }
        }.animation(sidebarMotion, value: hidden)
      }
      .background {
          HStack {
            if useNavigationShortcuts {
              Button("上一会话") { if acceptsShortcut { navigate(false) } }.keyboardShortcut("[", modifiers: .command)
                .disabled(!navigation.history.canGoBack)
              Button("下一会话") { if acceptsShortcut { navigate(true) } }.keyboardShortcut("]", modifiers: .command)
                .disabled(!navigation.history.canGoForward)
            }
            Button("新对话") { if acceptsShortcut { newChat() } }.keyboardShortcut("n")
            Button("搜索会话") { if acceptsShortcut { searchConversations() } }.keyboardShortcut("k")
            Button("刷新") { if acceptsShortcut { store.refresh() } }.keyboardShortcut("r")
            Button("放大文字") { if acceptsShortcut { ReadingPreferences.shared.zoom(1) } }.keyboardShortcut("=")
            Button("放大文字") { if acceptsShortcut { ReadingPreferences.shared.zoom(1) } }.keyboardShortcut("+")
            Button("缩小文字") { if acceptsShortcut { ReadingPreferences.shared.zoom(-1) } }.keyboardShortcut("-")
            Button("还原字号") { if acceptsShortcut { ReadingPreferences.shared.zoom(0) } }
              .keyboardShortcut("0", modifiers: [.command, .option])
          }.frame(width: 0, height: 0).opacity(0).allowsHitTesting(false).accessibilityHidden(true)
      }
    }.frame(minWidth: 760, minHeight: 480).background(Color(nsColor: .textBackgroundColor))
      .ignoresSafeArea()
      .environment(\.locale, Locale(identifier: "zh_CN"))
      #if !LEGACY_FOLDER_OPEN
        .task(id: model.incomingFolders?.id) { await openIncomingFolders() }
      #endif
      .onAppear {
        sessions.recent = store
        navigation.start(model, store: store)
        store.start(
          model,
          network: model.storage.lastPathComponent == "workspace.plist"
            && !CommandLine.arguments.contains("--check"))
      }
      .onDisappear {
        model.cancelProjectCheck()
        dismissFind()
        navigation.stop()
        store.stop()
      }
      #if !LEGACY_CHAT_FIND
        .onChange(of: model.chat?.id) { _, id in
          if let finder, id != finder.chat.id { dismissFind() }
        }
        .onChange(of: model.workspaceSuspended) { _, suspended in finder?.suspend(suspended) }
        .onReceive(store.accountDidChange) { _ in dismissFind() }
      #endif
      #if !LEGACY_WORKSPACE
        .onReceive(model.commands) { command in
          switch command {
          case .newChat: newChat()
          #if !LEGACY_PROJECT_TABS
            case .newProjectChat:
              guard let chat = model.chat, !chat.ended else { return }
              dismissFind()
              model.beginConversation(in: chat.projectDirectory, store: store)
            case .adjacentTab(let forward):
              guard let tab = model.adjacentTab?(forward) else { return }
              navigation.select(tab, model: model, store: store)
          #endif
          #if !LEGACY_NUMBERED_TABS
            case .numberedTab(let number):
              #if !LEGACY_NUMBERED_SIDEBAR
                if let sidebar = model.numberedSidebar { sidebar.select(number); return }
              #endif
              guard let tab = model.numberedTab?(number) else { return }
              model.cancelProjectCheck()
              navigation.select(tab, model: model, store: store)
          #endif
          case .chooseFolder: chooseFolder()
          case .search: searchConversations()
          #if !LEGACY_INSPECTOR
            case .inspector(let tab):
              guard let chat = model.chat, !chat.ended else { return }
              chat.inspector = chat.inspector == tab ? nil : tab
          #endif
          #if !LEGACY_CHAT_FIND
            case .findInChat: findInChat()
            case .findNext: findInChat(1)
            case .findPrevious: findInChat(-1)
          #endif
          #if !LEGACY_NAVIGATION
            case .goBack: navigate(false)
            case .goForward: navigate(true)
          #endif
          case .focusComposer:
            model.cancelProjectCheck()
            dismissFind()
            store.endSearch()
            model.focusComposer()
          }
        }
      #endif
      .onChange(of: model.tabs.map(\.id)) { _, ids in
        let live = Set(ids)
        Timeline.trim(live)
        MessageView.trim(live)
        store.observe(model.tabs)
      }
      .alert("会话操作", isPresented: Binding(
        get: { sessions.operationNotice != nil },
        set: { if !$0 { sessions.operationNotice = nil } }
      )) {
        Button("好") { sessions.operationNotice = nil }
      } message: {
        Text(sessions.operationNotice ?? "")
      }
      .sheet(item: $sessions.selection) { item in
        SessionSheet(item: item, sessions: sessions, model: model)
      }
  }
}
