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
  let query: Data?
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

// A repeating SwiftUI symbol effect kept invalidating the whole workspace
// even in a hidden window. Give AppKit just the image to animate.
private struct RunningSymbol: NSViewRepresentable {
  let activity: SessionActivity
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorScheme) private var scheme

  final class Icon: NSImageView {
    var symbol = ""
    var reduceMotion = false
    private var playing = false
    private var changes: AnyCancellable?

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      changes = window.map { window in
        let center = NotificationCenter.default
        return center.publisher(for: NSWindow.didChangeOcclusionStateNotification, object: window)
          .merge(with: center.publisher(for: .NSProcessInfoPowerStateDidChange))
          .receive(on: DispatchQueue.main)
          .sink { [weak self] _ in self?.syncPulse() }
      }
      syncPulse()
    }

    override func viewDidHide() { super.viewDidHide(); syncPulse() }
    override func viewDidUnhide() { super.viewDidUnhide(); syncPulse() }

    func syncPulse() {
      let active = !reduceMotion && !isHiddenOrHasHiddenAncestor
        && window?.occlusionState.contains(.visible) == true && !ProcessInfo.processInfo.isLowPowerModeEnabled
      guard playing != active else { return }
      playing = active
      if active { addSymbolEffect(.pulse, options: .repeating) }
      else { removeAllSymbolEffects(animated: false) }
    }
  }

  func makeNSView(context: Context) -> Icon {
    let icon = Icon()
    icon.symbolConfiguration = .init(pointSize: 12, weight: .medium)
    return icon
  }

  func updateNSView(_ icon: Icon, context: Context) {
    if icon.symbol != activity.icon {
      icon.symbol = activity.icon
      icon.image = NSImage(systemSymbolName: activity.icon, accessibilityDescription: nil)
    }
    let tint = scheme == .dark ? NSColor.labelColor.withAlphaComponent(0.88) : .controlAccentColor
    if icon.contentTintColor != tint { icon.contentTintColor = tint }
    icon.reduceMotion = reduceMotion
    icon.syncPulse()
  }
}

// Only the visible timestamp ticks. Session state, filtering and shortcut
// ordering don't depend on the clock.
private struct RecentTime: View {
  let date: Date

  var body: some View {
    TimelineView(.everyMinute) { clock in
      let minutes = max(0, Int(clock.date.timeIntervalSince(date) / 60))
      let stamp = switch minutes {
      case 0: "刚刚"
      case 1..<60: "\(minutes)m"
      case 60..<1440: "\(minutes / 60)h"
      default: "\(minutes / 1440)d"
      }
      Text(verbatim: stamp).font(.system(size: 12)).monospacedDigit()
        .foregroundStyle(Color(nsColor: .secondaryLabelColor)).lineLimit(1)
        .accessibilityLabel(TaskCenter.relative(date, now: clock.date))
    }.fixedSize()
  }
}

private struct SessionIndicator: View {
  @ObservedObject var chat: Chat
  let unread: Bool
  let status: String
  let updated: Date?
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
        RunningSymbol(activity: activity).sessionStatus(activity.label)
      } else if let label = chat.link.label {
        Image(systemName: chat.link == .offline ? "bolt.slash" : "arrow.triangle.2.circlepath")
          .sessionStatus(label)
      } else if chat.lastStatus == "failed" || !chat.error.isEmpty {
        Image(systemName: "exclamationmark.circle").foregroundStyle(.red).sessionStatus("执行失败或连接错误")
      } else if unread {
        Circle().fill(Color.accentColor).frame(width: 7, height: 7).sessionStatus("未读")
      } else if chat.hasEditorDraft {
        Image(systemName: "pencil").sessionStatus("有草稿")
      } else if let updated {
        RecentTime(date: updated)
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
  @EnvironmentObject private var keys: SidebarKeys.Hints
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

// Derive a project mark without touching the filesystem or fetching favicons.
// Home conversations have no distinct project, so tint their bubbles by ID.
private struct ProjectMark: View {
  let directory: String
  let session: String
  let engine: Engine

  private static let palette: [Color] = [
    .blue, .indigo, .teal, .orange, .pink, .purple, .green, .cyan
  ]

  var body: some View {
    let personal = directory.isEmpty || directory == NSHomeDirectory()
    let key = SidebarProject.key(personal ? session : directory)
    let name = (directory as NSString).lastPathComponent
    let color = name == "Tandem" ? Color.blue : Self.palette[Int(key[0]) % Self.palette.count]
    Group {
      if engine != .codex {
        Image(systemName: engine.icon).foregroundStyle(.indigo)
      } else if personal {
        Image(systemName: "bubble.left.fill").font(.system(size: 16))
          .foregroundStyle(color.gradient)
      } else {
        ZStack {
          RoundedRectangle(cornerRadius: 4.5, style: .continuous).fill(color.gradient)
          if name == "Tandem" {
            Image(systemName: "square.3.layers.3d").font(.system(size: 11, weight: .bold))
          } else if let initial = name.first(where: { $0.isLetter || $0.isNumber }) {
            Text(verbatim: initial.uppercased()).font(.system(size: 11, weight: .bold, design: .rounded))
              .lineLimit(1).minimumScaleFactor(0.7)
          } else {
            Image(systemName: "folder.fill").font(.system(size: 10))
          }
        }.foregroundStyle(.white).frame(width: 17, height: 17)
      }
    }.frame(width: 18, height: 18).accessibilityLabel(engine.rawValue)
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
  var onSearchSelect: (() -> Void)?
  @State private var hover = false
  @Environment(\.colorSchemeContrast) private var contrast
  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.shortcut == rhs.shortcut && lhs.attached == rhs.attached && lhs.grouped == rhs.grouped
      && SourceText.identical(lhs.query, rhs.query) && lhs.filter == rhs.filter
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
    return current(matching: results)
  }
  func select() {
    guard SourceText.identical(query, store.query), let row = selection else { return }
    onSearchSelect?()
    select(row)
  }
  fileprivate func select(_ row: RecentEntry, focus: Bool = false) {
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
      model.focusComposer(automatic: focus)
    }
  }
  var body: some View {
    let query = HistorySearch.Term(self.query).text
    let showPin = canManage && engine == .codex && (hover || pinned)
    let showArchive = canManage && hover
    let updated = attached && !hover && !showPin && query.isEmpty ? item.updated : nil
    HStack(spacing: 2) {
      if attached {
        ProjectMark(directory: item.cwd, session: item.id, engine: engine)
          .modifier(SidebarKeyHint(number: shortcut)).padding(.trailing, 6)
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
          SessionIndicator(chat: chat, unread: unread, status: item.status, updated: updated)
        } else if item.status == "waitingOnApproval" {
          Image(systemName: "hand.raised.fill").foregroundStyle(.orange).sessionStatus("等待审批")
        } else if item.status == "waitingOnUserInput" {
          Image(systemName: "questionmark.bubble").foregroundStyle(Color.accentColor).sessionStatus("等待回答")
        } else if item.status == "active" {
          RunningSymbol(activity: .working).sessionStatus(SessionActivity.working.label)
        } else if item.status == "systemError" {
          Image(systemName: "exclamationmark.circle").foregroundStyle(.red).sessionStatus("连接错误")
        } else if unread {
          Circle().fill(Color.accentColor).frame(width: 7, height: 7).sessionStatus("未读")
        } else if let updated {
          RecentTime(date: updated)
        }
      }.frame(width: updated == nil ? 15 : nil)
        .frame(minWidth: 15).modifier(SidebarKeyHint(number: attached ? nil : shortcut))
    }.padding(.horizontal, 9).frame(height: query.isEmpty ? 32 : 48)
      .background(
        selected ? (attached ? Color.primary.opacity(contrast == .increased ? 0.18 : 0.075) : Color.accentColor.opacity(0.12))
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
        if !isSearchResult, engine == .codex && canManage { store.hover(inside ? item : nil) }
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
struct SidebarToggle: View {
  let hidden: Bool
  let action: () -> Void
  var circular = false
  private var motion = InterfaceMotion()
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
    .animation(motion.feedback, value: hovered)
    .onHover { hovered = $0 }
    .keyboardShortcut("s", modifiers: [.command, .control])
    .accessibilityLabel(hidden ? "展开侧栏" : "收起侧栏")
    .controlHint(hidden ? "展开侧栏" : "收起侧栏", shortcut: "⌃⌘S")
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

// Desk keeps the last rendered slots while the list is hidden or searching.
// While Command is down, only the next order changes. The visible badges,
// native menu and key actions all keep addressing the same conversations.
@MainActor final class SidebarKeys: ObservableObject {
  // Retaining a rendered row here would also retain its Chat and transcript
  // after closing a tab with the sidebar collapsed.
  struct Target: Equatable {
    let id: HistorySearch.Row
    let item: RecentEntry
    let chatID: UUID?
    let generation: Int?
    let filter: SessionScope
  }
  @MainActor final class Hints: ObservableObject {
    @Published fileprivate(set) var held = false
  }
  let hints = Hints()
  private weak var model: Model?
  private weak var sessions: Sessions?
  private weak var window: NSWindow?
  private var targets = [Target]()
  private var pending: [Target]?
  private var monitor: Any?

  static func eligible(_ chat: Chat?, in model: Model) -> Bool {
    guard let chat else { return true }
    #if !LEGACY_PROJECT_TABS
      if model.previousLoginTabs.contains(chat.id) { return false }
    #endif
    #if !LEGACY_SESSION_WRITER
      if chat.requiresAccountConfirmation || chat.archiving { return false }
    #endif
    return !chat.ended
  }
  private func resolve(_ number: Int) -> (RecentRow, RecentEntry, Chat?)? {
    guard (1...9).contains(number), number <= targets.count, let model, let sessions,
      let store = sessions.recent else { return nil }
    let target = targets[number - 1]
    let chat = target.chatID.flatMap { id in model.tabs.first { $0.id == id } }
    guard chat?.id == target.chatID else { return nil }
    let row = RecentRow(item: target.item, query: "", generation: target.generation, isSearchResult: false,
      chat: chat, selected: false, pinned: false, unread: false, store: store, sessions: sessions,
      model: model, filter: target.filter)
    guard let entry = row.selection else { return nil }
    let tab = chat ?? model.tabs.first { $0.codex && $0.sessionID == entry.id }
    guard Self.eligible(tab, in: model), tab != nil || RecentRow.canOpen(entry, in: model) else { return nil }
    return (row, entry, tab)
  }
  func item(_ number: Int) -> (title: String, cwd: String, selected: Bool)? {
    guard let (_, entry, tab) = resolve(number) else { return nil }
    return (entry.title, entry.cwd, tab != nil && tab === model?.chat)
  }
  func select(_ number: Int) {
    guard let (row, entry, _) = resolve(number) else { return }
    model?.cancelProjectCheck()
    // The saved slot belongs to the normal list, independent of the text
    // in a search field opened since that list was displayed.
    row.select(entry, focus: true)
  }
  private func commandOnly(_ flags: NSEvent.ModifierFlags) -> Bool {
    flags.intersection([.command, .option, .control, .shift, .function]) == .command
  }
  func syncModifiers() {
    let active = window?.isKeyWindow == true && NSApp.modalWindow == nil && window?.attachedSheet == nil
    modifiersChanged(active ? NSEvent.modifierFlags : [])
  }
  func modifiersChanged(_ flags: NSEvent.ModifierFlags) {
    if flags.contains(.command) {
      if pending == nil { pending = targets }
    } else if let next = pending {
      // Only re-render the list if a refresh actually moved its badges.
      if !targets.elementsEqual(next, by: { $0.id == $1.id }) { objectWillChange.send() }
      pending = nil
      targets = next
    }
    let show = commandOnly(flags)
    if hints.held != show { hints.held = show }
  }
  func displayed(_ rows: [Target]?) -> [Target]? {
    guard let rows else { return nil }
    return pending == nil ? rows : targets
  }
  func resetAccount() {
    targets.removeAll()
    if pending != nil { pending = [] }
  }
  func update(_ rows: [Target]?, in model: Model, sessions: Sessions) {
    guard let rows else { return }
    #if !LEGACY_WORKSPACE
      window = model.workspaceWindow
    #endif
    self.model = model
    self.sessions = sessions
    if pending == nil { targets = rows } else { pending = rows }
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
      if event.type == .flagsChanged { self.modifiersChanged(event.modifierFlags) }
      #if LEGACY_NUMBERED_SIDEBAR
        if event.type == .keyDown, self.commandOnly(event.modifierFlags), let key = event.charactersIgnoringModifiers,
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
    pending = nil
    model = nil
    sessions = nil
    window = nil
    if hints.held { hints.held = false }
  }
}
#if !LEGACY_NUMBERED_SIDEBAR
  extension SidebarKeys: NumberedSidebar {}
#endif

struct TaskCenter: View {
  typealias Item = RecentStore.TaskItem
  @ObservedObject private var store: RecentStore
  @ObservedObject private var feed: RecentStore.TaskFeed
  private let onOpen: () -> Void

  init(store: RecentStore, onOpen: @escaping () -> Void = {}) {
    self.store = store
    feed = store.taskFeed
    self.onOpen = onOpen
  }

  static func relative(_ date: Date, now: Date) -> String {
    let elapsed = max(0, Int(now.timeIntervalSince(date)))
    if elapsed < 60 { return "刚刚" }
    if elapsed < 3600 { return "\(elapsed / 60) 分钟前" }
    if elapsed < 86400 { return "\(elapsed / 3600) 小时前" }
    return "\(elapsed / 86400) 天前"
  }

  private func status(_ item: Item) -> (icon: String, color: Color, label: String) {
    if item.approvals > 0 || item.questions > 0 {
      let actions = [item.approvals > 0 ? "待审批" : nil, item.questions > 0 ? "待回答" : nil].compactMap { $0 }
      let count = item.approvals + item.questions
      return (item.approvals > 0 ? "hand.raised.fill" : "questionmark.bubble.fill", .orange,
        actions.joined(separator: "、") + (count > 1 ? " · \(count) 项" : ""))
    }
    if let finish = item.finish {
      let failed = finish.result.status == "failed"
      let done = finish.result.status == "completed"
      var label = finish.result.label
      if let seconds = finish.seconds {
        label += seconds < 60 ? " · 用时 \(seconds) 秒" : " · 用时 \(seconds / 60) 分 \(seconds % 60) 秒"
      }
      return (failed ? "exclamationmark.circle.fill" : done ? "checkmark.circle.fill" : "stop.circle",
        failed ? .red : done ? .green : .secondary, label)
    }
    if item.started != nil { return ("clock", .accentColor, "运行中") }
    return ("bell.slash", .secondary, "已静音完成提示")
  }

  private func row(_ item: Item, now: Date) -> some View {
    let info = status(item)
    let mute = item.muted ? "取消静音" : "静音完成提示"
    return HStack(spacing: 4) {
      Button {
        if store.openTask(item) { onOpen() }
      } label: {
        HStack(spacing: 9) {
          Image(systemName: info.icon).foregroundStyle(info.color).frame(width: 17)
          VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
              Text(verbatim: item.title).fontWeight(.medium).truncationMode(.middle)
              if item.unread {
                Circle().fill(Color.accentColor).frame(width: 6, height: 6).accessibilityLabel("未读")
              }
            }
            HStack(spacing: 5) {
              Text(info.label)
              Spacer(minLength: 0)
              if let finish = item.finish {
                Text(Self.relative(finish.date, now: now))
              } else if let start = item.started {
                Text(start, style: .timer)
              }
            }.font(.caption).monospacedDigit().foregroundStyle(.secondary)
          }
        }.lineLimit(1).padding(.horizontal, 7).frame(height: 46).contentShape(Rectangle())
          .modifier(ControlHighlight(shape: RoundedRectangle(cornerRadius: 7)))
      }
      .help("查看「\(item.title)」").accessibilityIdentifier("task.open.\(item.id.uuidString)")
      Button { store.toggleTaskMute(item) } label: {
        Image(systemName: item.muted ? "bell.slash.fill" : "bell")
          .foregroundStyle(item.muted ? Color.accentColor : Color.secondary)
          .frame(width: 28, height: 28).contentShape(Rectangle())
          .modifier(ControlHighlight(shape: Circle()))
      }
      .help("\(mute) · 仅本次打开此会话期间有效，待回应和未读仍会保留")
      .accessibilityLabel("\(mute)「\(item.title)」").accessibilityIdentifier("task.mute.\(item.id.uuidString)")
    }
  }

  var body: some View {
    let groups = store.taskGroups()
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        Text("任务通知中心").font(.headline)
        Spacer()
        Text("已打开的会话").font(.caption).foregroundStyle(.secondary)
      }.padding(.horizontal, 15).frame(height: 40)
      Divider()
      if groups.isEmpty {
        Label("暂无任务", systemImage: "checkmark.circle").foregroundStyle(.secondary)
          .frame(maxWidth: .infinity).frame(height: 80)
      } else {
        // Recompute relative labels only while the panel is mounted. Native
        // timer text updates independently of the list and its data source.
        let height = groups.values.reduce(8) { $0 + 27 + 46 * $1.count }
        TimelineView(.periodic(from: .now, by: 60)) { context in
          ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
              ForEach(Item.Group.allCases, id: \.self) { group in
                if let items = groups[group] {
                  Text("\(group.rawValue) · \(items.count)").font(.caption.weight(.medium))
                    .foregroundStyle(.secondary).padding(.leading, 7).frame(height: 27)
                  ForEach(items) { item in row(item, now: context.date) }
                }
              }
            }.padding(.horizontal, 8).padding(.vertical, 4)
          }
        }.frame(height: CGFloat(min(height, 348)))
      }
      Divider()
      Button {
        store.notificationError = nil
        store.completionAlerts.configure()
      } label: {
        HStack {
          Label("macOS 通知设置", systemImage: store.alertsAllowed ? "bell" : "bell.slash")
          Spacer()
          Text(store.alertsAllowed ? "已开启" : "未开启").foregroundStyle(.secondary)
          Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
        }.font(.callout).padding(.horizontal, 15).frame(height: 38).contentShape(Rectangle())
      }.accessibilityIdentifier("task.settings")
      if let error = store.notificationError {
        Text(verbatim: error).font(.caption).foregroundStyle(.red).lineLimit(2)
          .padding(.horizontal, 15).padding(.bottom, 10)
      }
    }
    .foregroundStyle(.primary).frame(width: 330)
  }
}

struct SidebarFooter: View {
  let meter: Meter
  @ObservedObject var store: RecentStore
  let sessions: Sessions
  @Binding var style: SidebarStyle
  @State private var showingTasks = false
  private var glass = GlassMode()

  var body: some View {
    VStack(spacing: 8) {
      Rectangle().fill(.primary.opacity(0.10)).frame(height: 0.5).padding(.horizontal, 4)
        .accessibilityHidden(true)
      HStack(spacing: 3) {
        WeekButton(meter: meter)
        Spacer(minLength: 0)
        let pending = store.pendingTaskCount
        Button { showingTasks.toggle() } label: {
          Image(systemName: "bell").frame(width: 28, height: 28)
            .overlay(alignment: .topTrailing) {
              if pending > 0 {
                Text(pending > 9 ? "9+" : String(pending)).font(.system(size: 9, weight: .bold))
                  .foregroundStyle(.white).padding(.horizontal, 3).frame(minWidth: 14, minHeight: 14)
                  .background(Color.red, in: Capsule()).offset(x: 2, y: -1)
              }
            }
        }.buttonStyle(SidebarFooterStyle()).controlHint("任务通知中心")
          .accessibilityLabel("任务通知中心").accessibilityValue("\(pending) 个会话需要处理")
          .accessibilityIdentifier("task.center")
          .popover(isPresented: $showingTasks, arrowEdge: .bottom) {
            TaskCenter(store: store) { showingTasks = false }.buttonStyle(.plain)
          }
          .onReceive(store.accountDidChange) { showingTasks = false }
        Button {
          sessions.present(.library, .codex)
        } label: {
          Image(systemName: "archivebox")
        }.buttonStyle(SidebarFooterStyle()).controlHint("已归档").accessibilityLabel("已归档会话")
        Button {
          NotificationCenter.default.post(name: Notification.Name("Tandem.openSettings"), object: nil)
        } label: {
          Image(systemName: "gearshape")
        }.buttonStyle(SidebarFooterStyle()).controlHint("设置", shortcut: "⌘,").accessibilityLabel("设置")
          .contextMenu {
            Button("查看使用引导…") {
              NotificationCenter.default.post(name: FirstRun.show, object: nil)
            }
            Divider()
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
  private var motion = InterfaceMotion()
  @State private var hovered = false

  func makeBody(configuration: Configuration) -> some View {
    let fill = configuration.isPressed ? 0.13 : hovered ? 0.07 : 0
    configuration.label
      .font(.system(size: 14))
      .foregroundStyle(.primary.opacity(hovered ? 1 : 0.72))
      .frame(minWidth: 28, minHeight: 28)
      .background(.primary.opacity(fill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
      .contentShape(Rectangle())
      .animation(motion.feedback, value: hovered)
      .animation(motion.press, value: configuration.isPressed)
      .onHover { hovered = $0 }
  }
}

// Reserve the same space for a path, a message and an archive result.
// Moving through hits never changes the height of the scrolling list.
struct SessionResultPreview: View {
  let item: HistorySearch.Preview?
  let open: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      if let item {
        HStack(spacing: 4) {
          Image(systemName: item.archived ? "archivebox" : "eye").accessibilityHidden(true)
          Text(item.label).fontWeight(.medium)
          Spacer(minLength: 2)
          Button(action: open) {
            HStack(spacing: 3) {
              Text(item.archived ? "恢复…" : "打开")
              Image(systemName: "return").accessibilityHidden(true)
            }.contentShape(Rectangle())
          }.buttonStyle(.plain).foregroundStyle(Color.accentColor)
            .help(item.archived ? "确认恢复后打开" : "打开会话")
        }.font(.caption).foregroundStyle(.secondary)
        highlighted(item.title, query: item.query).font(.system(size: 13, weight: .medium)).lineLimit(2)
        highlighted(item.detail, query: item.query).font(.system(size: 12)).lineLimit(4)
          .foregroundStyle(.secondary).frame(maxHeight: .infinity, alignment: .topLeading)
      } else {
        Spacer()
        Text("↑ ↓ 预览会话").font(.callout)
        Text("回车打开 · Esc 返回草稿").font(.caption).foregroundStyle(.secondary)
        Spacer()
      }
    }
    .padding(.horizontal, 10).padding(.vertical, 9)
    .frame(maxWidth: .infinity, alignment: .leading).frame(height: 120, alignment: .topLeading)
    .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
    .accessibilityIdentifier("sessions.search.preview")
  }
}

struct Recents: View {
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
  @State private var composing = false
  @State private var selectRequest = 0
  @State private var revealRequest = 0
  @State private var choice: (query: String, row: HistorySearch.Row)?
  private var preferred: HistorySearch.Row? {
    guard let choice, SourceText.identical(choice.query, store.query) else { return nil }
    return choice.row
  }
  @State private var showSearch = false
  @ObservedObject var keys: SidebarKeys
  @State private var filter = SessionScope.all
  @ObservedObject var history: HistoryLookup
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
          let id = HistorySearch.Row.history(hit.id, archived: archived)
          Button { selectResult(id); open(hit, for: query) } label: {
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
            .searchRow(id, highlight: highlight)
            .onContinuousHover { phase in previewOnMove(phase, id: id) }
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
    guard showSearch, let target else { return }
    selectResult(target)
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
    }
    closeSearch()
  }
  private func selectResult(_ row: HistorySearch.Row) {
    guard showSearch, preferred != row else { return }
    choice = (store.query, row)
  }
  // Scrolling to the keyboard selection can move rows under a stationary
  // pointer. Only a real pointer move should take over the selection.
  private func previewOnMove(_ phase: HoverPhase, id: HistorySearch.Row) {
    if case .active = phase, !composing, NSApp.currentEvent?.type == .mouseMoved { selectResult(id) }
  }
  func beginSearch() {
    model.cancelProjectCheck()
    willSearch()
    model.finishComposition()
    focus = 0
    store.hover(nil)
    if !showSearch, let last = history.position(generation: store.searchGeneration, in: store),
      store.query.isEmpty || SourceText.identical(store.query, last.input) {
      store.query = last.input
      choice = last.row.map { (last.input, $0) }
    }
    if showSearch || !store.query.isEmpty { selectRequest += 1 }
    revealRequest &+= 1
    showSearch = true
    searching = true
  }
  private func pauseSearch() {
    guard showSearch else { return }
    let row = preferred ?? matchingRows(tabs, selected: selected, alerts: alerts).results?.target(nil)
    history.pause(.init(input: store.query, row: row, generation: store.searchGeneration))
  }
  func closeSearch(restoreFocus: Bool = true) {
    pauseSearch()
    archivedHit = nil
    searchError = nil
    choice = nil
    store.query = ""
    composing = false
    selectRequest = 0
    searching = false
    showSearch = false
    if restoreFocus { model.focusComposer { !showSearch } }
  }
  @ViewBuilder func label(_ name: String) -> some View {
    Text(name).font(.system(size: attached ? 13 : 12, weight: attached ? .regular : .medium)).foregroundStyle(.secondary)
      .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 9).padding(.top, 13)
      .padding(.bottom, 4).accessibilityAddTraits(.isHeader)
  }
  private func sessionList<Content: View>(reveal: SidebarRowID?,
    @ViewBuilder content: @escaping () -> Content) -> some View {
    let target = SidebarReveal(row: reveal, grouped: grouped, request: revealRequest,
      query: showSearch ? Data(store.query.utf8) : nil)
    return ScrollViewReader { proxy in
      // Reset cached lazy rows on exact query or layout changes. Otherwise
      // project marks and shortcut positions can survive a style switch.
      ScrollView { content().id(target.query).id(attached) }.scrollIndicators(.hidden)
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
    var item = recent(entry, c, pinned: pinned, highlighted: highlight != nil, shortcut: shortcut)
    if showSearch { item.onSearchSelect = { selectResult(id) } }
    return item.equatable()
      // Rebuild the AppKit hit target and its tooltip after a directory move.
      // Keep the outer scroll anchor stable for keyboard navigation.
      .id(SidebarDirectoryID(anchor: SidebarRowID(row: id, pinned: pinned), directory: Data(entry.cwd.utf8)))
      .searchRow(id, highlight: highlight, pinned: pinned)
      .onContinuousHover { phase in if showSearch { previewOnMove(phase, id: id) } }
  }
  @ViewBuilder private func searchField(_ target: @escaping (Int) -> HistorySearch.Row?, generation: Int?) -> some View {
    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
    SessionSearchField(
      prompt: fullText && filter == .all ? (compact ? "搜索会话" : "搜索标题、路径和正文") : "搜索标题或路径",
      // Dismantling the field can deliver a final editing notification
      // after Escape, a conversation switch, or an account change.
      text: Binding(get: { store.query }, set: { value in
        if showSearch, generation == store.searchGeneration {
          choice = nil
          store.query = value
        }
      }), focused: $searching,
      move: { step in if let row = target(step) { selectResult(row) } },
      submit: { submit(target(0)) },
      cancel: { closeSearch() }, selectRequest: selectRequest, composing: $composing
    ).frame(maxWidth: .infinity).help("用 ↑ ↓ 预览会话，回车打开，Esc 返回草稿")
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
    }.controlHint("选择文件夹新建对话", shortcut: "⇧⌘N").accessibilityLabel("选择文件夹新建对话")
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
    }.controlHint("在默认目录新建对话", shortcut: "⌘N").accessibilityLabel("新对话")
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
          HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").frame(width: 18)
            Text("搜索会话").lineLimit(1)
            Spacer(minLength: 0)
            if !compact { Text("⌘K").font(.caption) }
          }.font(.system(size: 14)).foregroundStyle(.primary.opacity(0.82))
            .padding(.horizontal, 7).frame(height: 32).contentShape(Rectangle())
            .modifier(ControlHighlight(shape: RoundedRectangle(cornerRadius: 8, style: .continuous)))
        }.controlHint("搜索会话", shortcut: "⌘K").accessibilityLabel("搜索会话")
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
        }.controlHint("搜索会话", shortcut: "⌘K").accessibilityLabel("搜索会话")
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
        Image(systemName: "chevron.right").font(.system(size: 9, weight: .medium))
          .rotationEffect(.degrees(closed ? 0 : 90))
        Spacer(minLength: 4)
        if closed { Text(group.items.count.formatted()).monospacedDigit() }
      }.font(.system(size: 13)).foregroundStyle(.secondary)
        .padding(.horizontal, 9).frame(height: 28).contentShape(Rectangle())
    }.buttonStyle(.plain).padding(.top, 11)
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
    let highlight = results?.target(preferred)
    func titleID(_ id: String) -> HistorySearch.Row {
      .title(id, tab: showSearch ? opened[id]?.id : nil)
    }
    func preview() -> HistorySearch.Preview? {
      guard let highlight, let results else { return nil }
      if let hit = results.hit(for: highlight) {
        return .init(title: hit.title, cwd: hit.cwd, query: resultQuery, hit: hit)
      }
      if case .local(let id) = highlight, let tab = local.first(where: { $0.id == id }) {
        return .init(title: tab.title, cwd: tab.projectDirectory, query: resultQuery)
      }
      let matches: (RecentEntry) -> Bool = { titleID($0.id) == highlight }
      guard let row = pinned.first(where: matches) ?? recents.first(where: matches) else { return nil }
      return .init(title: row.title, cwd: row.cwd, query: resultQuery)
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
      func add(_ entry: RecentEntry, _ tab: Chat?, _ id: HistorySearch.Row) {
        guard SidebarKeys.eligible(tab, in: model), tab != nil || RecentRow.canOpen(entry, in: model) else { return }
        targets.append(.init(id: id, item: entry, chatID: tab?.id, generation: generation, filter: filter))
      }
      if !grouped {
        for c in local {
          add(RecentEntry(Session(id: c.sessionID, title: c.title, cwd: c.projectDirectory)), c, .local(c.id))
          if targets.count == 9 { return targets }
        }
      }
      for r in pinned {
        add(r, opened[r.id], .recent(r.id))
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
      let targets = showSearch || focus > 0 || !store.query.isEmpty || model.workspaceWindow == nil ? nil : shortcuts()
    #endif
    let displayed = keys.displayed(targets)
    func number(_ id: HistorySearch.Row) -> Int? { displayed?.firstIndex { $0.id == id }.map { $0 + 1 } }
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
        LazyVStack(spacing: attached ? 3 : 1) {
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
      if showSearch {
        SessionResultPreview(item: preview()) { submit(target(step: 0)) }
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
      .environmentObject(keys.hints)
      .onChange(of: targets, initial: true) { _, rows in keys.update(rows, in: model, sessions: sessions) }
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
      .onChange(of: highlight) { _, row in if let row { selectResult(row) } }
      .onChange(of: store.searchGeneration) { _, _ in
        if showSearch { closeSearch(restoreFocus: false) }
        history.stop()
      }
      .onReceive(store.cancelSearch) { _ in
        if showSearch { closeSearch(restoreFocus: false) }
      }
      .onReceive(store.archiveChanged) { change in
        if archivedHit?.hit.id == change.id { archivedHit = nil }
      }
      .onChange(of: request, initial: true) { _, next in
        archivedHit = nil
        if showSearch { history.resume(next, in: store) }
      }
      .onDisappear { pauseSearch() }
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
