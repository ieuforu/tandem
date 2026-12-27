import Combine
import SwiftUI

#if LIVE
  @testable import TandemCore
#endif
extension View {
  @ViewBuilder func surface(_ radius: CGFloat) -> some View {
    let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
    if #available(macOS 26, *) {
      self.glassEffect(.regular, in: shape)
    } else {
      self.background(.thinMaterial, in: shape)
    }
  }
}
private extension View {
  func sessionStatus(_ value: String) -> some View {
    help(value).accessibilityLabel(value)
  }
  func searchRow(_ id: HistorySearch.Row, highlight: HistorySearch.Row?) -> some View {
    background {
      if highlight == id {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        shape.fill(Color.accentColor.opacity(0.12))
          .overlay(shape.strokeBorder(Color.accentColor.opacity(0.5)))
      }
    }.accessibilityAddTraits(highlight == id ? .isSelected : []).id(id)
  }
}
private struct SessionIndicator: View {
  @ObservedObject var chat: Chat
  let unread: Bool
  var body: some View {
    Group {
      if !chat.requests.isEmpty {
        Image(systemName: "hand.raised.fill").foregroundStyle(.orange).sessionStatus("等待审批")
      } else if chat.running {
        ProgressView().controlSize(.mini).sessionStatus(chat.stopping ? "正在停止" : "运行中")
      } else if let label = chat.link.label {
        Image(systemName: chat.link == .offline ? "bolt.slash" : "arrow.triangle.2.circlepath")
          .sessionStatus(label)
      } else if chat.lastStatus == "failed" || !chat.error.isEmpty {
        Image(systemName: "exclamationmark.circle").foregroundStyle(.red).sessionStatus("执行失败或连接错误")
      } else if unread {
        Circle().fill(Color.accentColor).frame(width: 7, height: 7).sessionStatus("未读")
      } else if !chat.draft.isEmpty || !chat.photos.isEmpty {
        Image(systemName: "pencil").sessionStatus("有草稿")
      }
    }.font(.system(size: 12)).foregroundStyle(.secondary)
  }
}
private struct RowHitArea: NSViewRepresentable {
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
private struct RecentRow: View, Equatable {
  let item: RecentEntry
  let query: String
  let isSearchResult: Bool
  let chat: Chat?
  let selected: Bool
  let pinned: Bool
  let unread: Bool
  let store: RecentStore
  let sessions: Sessions
  let model: Model
  @State private var hover = false
  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.query == rhs.query && lhs.item == rhs.item && lhs.chat === rhs.chat && lhs.selected == rhs.selected
      && lhs.pinned == rhs.pinned && lhs.unread == rhs.unread && lhs.isSearchResult == rhs.isSearchResult
  }
  var engine: Engine { chat?.engine ?? .codex }
  var canManage: Bool { !item.id.isEmpty }
  func action(_ op: Sessions.Operation) {
    guard canManage else { return }
    sessions.present(op, engine, item.session)
  }
  func select() {
    guard query == store.query else { return }
    (NSApp.keyWindow?.firstResponder as? MessageView)?.finishComposition()
    store.choose(item, tab: chat)
    if isSearchResult {
      store.endSearch()
      model.focusComposer()
    }
  }
  var body: some View {
    HStack(spacing: 2) {
      if query.isEmpty {
        Text(verbatim: item.id.isEmpty && !item.cwd.isEmpty && item.cwd != NSHomeDirectory()
          ? item.title + " · " + URL(fileURLWithPath: item.cwd).lastPathComponent : item.title)
          .font(.system(size: 15)).lineLimit(1).truncationMode(.tail)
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
      if hover && canManage {
        HStack(spacing: 0) {
          if engine == .codex {
            Button {
              store.toggle(item.id)
            } label: {
              Image(systemName: pinned ? "pin.slash" : "pin").frame(width: 22, height: 27)
                .contentShape(Rectangle())
            }.help(pinned ? "取消置顶" : "置顶")
          }
          Button {
            action(.archive)
          } label: {
            Image(systemName: "archivebox").frame(width: 22, height: 27).contentShape(Rectangle())
          }.help("归档")
        }.buttonStyle(.plain).foregroundStyle(.secondary).font(.system(size: 12))
          .accessibilityHidden(true)
      }
      ZStack {
        if item.status == "waitingOnApproval" {
          Image(systemName: "hand.raised.fill").foregroundStyle(.orange).sessionStatus("等待审批")
        } else if let chat {
          SessionIndicator(chat: chat, unread: unread)
        } else if item.status == "active" {
          ProgressView().controlSize(.mini).sessionStatus("运行中")
        } else if item.status == "systemError" {
          Image(systemName: "exclamationmark.circle").foregroundStyle(.red).sessionStatus("连接错误")
        } else if unread {
          Circle().fill(Color.accentColor).frame(width: 7, height: 7).sessionStatus("未读")
        }
      }.frame(width: 15)
    }.padding(.horizontal, 9).frame(height: query.isEmpty ? 32 : 48)
      .background(
        selected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(hover ? 0.045 : 0),
        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
      )
      .contentShape(Rectangle())
      .overlay {
        RowHitArea(buttons: hover && canManage ? (engine == .codex ? 2 : 1) : 0) { n in
          // Closing a search can put another row beneath the second click.
          if n == 2 {
            if canManage, model.chat?.engine == engine, model.chat?.sessionID == item.id { action(.rename) }
          } else { select() }
        }
      }
      .accessibilityElement(children: .combine)
      .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
      .accessibilityAction { select() }
      .accessibilityActions {
        if canManage {
          if engine == .codex {
            Button(pinned ? "取消置顶" : "置顶") { store.toggle(item.id) }
          }
          Button("重命名") { action(.rename) }
          Button("归档") { action(.archive) }
        }
      }
      .onHover { inside in
        hover = inside
        if engine == .codex && canManage { store.hover(inside ? item : nil) }
      }
      .help(item.title + "\n" + item.cwd)
      .contextMenu {
        if engine == .codex && canManage {
          Button(pinned ? "取消置顶" : "置顶", systemImage: "pin") { store.toggle(item.id) }
        }
        if item.cwd.hasPrefix("/") {
          Button("在此目录新建对话", systemImage: "folder.badge.plus") {
            model.beginConversation(in: item.cwd, store: store)
          }
          Button("在访达中显示目录", systemImage: "folder") {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.cwd, isDirectory: true)])
          }
          Button("复制目录路径", systemImage: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(item.cwd, forType: .string)
          }
          Divider()
        }
        if canManage { SessionActions(sessions: sessions, engine: engine, row: item.session) }
        if canManage {
          Button("复制会话 ID", systemImage: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(item.id, forType: .string)
          }
        }
        if let chat {
          Button("关闭会话", systemImage: "xmark") { model.dismiss(chat) }.disabled(chat.running)
        }
        Divider()
        Button("已归档…", systemImage: "archivebox") { sessions.present(.library, engine) }
      }
  }
}
private struct SidebarToggle: View {
  let hidden: Bool
  let action: () -> Void
  @State private var hovered = false
  var body: some View {
    Button(action: action) {
      Image(systemName: "sidebar.left").font(.system(size: 14, weight: .medium))
        .foregroundStyle(hovered ? Color.primary : Color.secondary)
        .frame(width: hidden ? 36 : 28, height: hidden ? 36 : 28)
        .background(Color.primary.opacity(hovered ? 0.065 : 0), in: RoundedRectangle(cornerRadius: hidden ? 18 : 7))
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

  @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
    var parent: SessionSearchField
    init(_ parent: SessionSearchField) { self.parent = parent }
    func controlTextDidBeginEditing(_ notification: Notification) {
      if !parent.focused { parent.focused = true }
    }
    func controlTextDidEndEditing(_ notification: Notification) {
      if parent.focused { parent.focused = false }
    }
    func controlTextDidChange(_ notification: Notification) {
      guard let field = notification.object as? NSTextField else { return }
      parent.text = field.stringValue
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
      guard !textView.hasMarkedText() else { return false }
      switch command {
      case #selector(NSResponder.moveUp(_:)): parent.move(-1)
      case #selector(NSResponder.moveDown(_:)): parent.move(1)
      case #selector(NSResponder.insertNewline(_:)): parent.submit()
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
    field.setAccessibilityLabel("搜索会话")
    return field
  }
  func updateNSView(_ field: NSTextField, context: Context) {
    context.coordinator.parent = self
    if field.placeholderString != prompt { field.placeholderString = prompt }
    if field.stringValue != text, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
      field.stringValue = text
    }
    if focused, field.currentEditor() == nil {
      DispatchQueue.main.async { [weak field] in
        guard let field, focused, !field.isHiddenOrHasHiddenAncestor, field.currentEditor() == nil else { return }
        field.window?.makeFirstResponder(field)
      }
    }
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
  let collapse: () -> Void
  let compact: Bool
  @State private var searching = false
  @State private var choice: HistorySearch.Row?
  @State private var showSearch = false
  @State private var filter = "全部"
  @StateObject private var history = HistoryLookup()
  @AppStorage("Tandem.search.fullText") private var fullText = true
  @AppStorage("Tandem.search.archived") private var searchArchived = true
  @State private var archivedHit: HistorySearch.Hit?
  @State private var searchError: String?
  private var request: HistorySearch.Query? {
    guard showSearch, fullText, filter == "全部", let generation = store.searchGeneration else { return nil }
    let query = HistorySearch.Query(store.query, includeArchived: searchArchived, generation: generation)
    return query.text.isEmpty ? nil : query
  }
  private func open(_ hit: HistorySearch.Hit, confirmed: Bool = false) {
    guard let request, request == history.query, store.searchIsCurrent(request.generation) else { return }
    if hit.archived && !confirmed {
      archivedHit = hit
      return
    }
    let row = Session(id: hit.id, title: hit.title, cwd: hit.cwd, updated: hit.updated)
    Task { @MainActor in
      guard request == history.query, store.searchIsCurrent(request.generation) else { return }
      if hit.archived {
        guard !sessions.working else { searchError = "请等待当前会话操作完成。"; return }
        await sessions.apply(.init(engine: .codex, operation: .library), row: row, model: model,
          generation: request.generation)
        if let error = sessions.failure { searchError = error; return }
        guard request == history.query, store.searchIsCurrent(request.generation) else { return }
      }
      store.choose(RecentEntry(row))
      closeSearch()
      if hit.bodyMatch, let chat = model.chat, chat.codex, chat.sessionID == hit.id {
        Timeline.find(request.text, in: chat, snippet: hit.snippet) { [weak chat] in
          if let chat, chat === model.chat { searchError = "已打开会话，但在加载的消息中未找到该内容。" }
        }
      }
    }
  }
  @ViewBuilder private func searchPage(_ archived: Bool, _ query: HistorySearch.Query,
    highlight: HistorySearch.Row?) -> some View {
    if let page = history.pages[archived] {
      let number = history.number(archived)
      if !page.hits.isEmpty || number > 1 || !page.next.isEmpty {
        label(archived ? "已归档" : "全部历史")
        ForEach(page.hits) { hit in
          Button { open(hit) } label: {
            VStack(alignment: .leading, spacing: 3) {
              highlighted(hit.title, query: query.text).font(.system(size: 14)).lineLimit(1)
              highlighted(hit.snippet.isEmpty ? hit.cwd : hit.snippet, query: query.text)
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
            Button("上一页") { history.page(archived: archived, forward: false) }.disabled(number == 1)
            Text("第 \(number) 页").foregroundStyle(.secondary)
            Button("下一页") { history.page(archived: archived, forward: true) }.disabled(page.next.isEmpty)
          }.buttonStyle(.link).disabled(history.busy).font(.caption).padding(.vertical, 5)
        }
      }
    }
  }
  @ViewBuilder private func historyContent(_ query: HistorySearch.Query, noLocal: Bool,
    highlight: HistorySearch.Row?) -> some View {
    if history.query == query {
      searchPage(false, query, highlight: highlight)
      if query.includeArchived { searchPage(true, query, highlight: highlight) }
      if history.busy {
        ProgressView("正在搜索历史会话…").controlSize(.small).padding()
      } else if history.failure {
        Button(history.failureMessage) { history.retry(query) }.buttonStyle(.link).padding(.vertical, 12)
      } else if noLocal && history.pages.values.allSatisfy({ $0.hits.isEmpty }) {
        VStack(spacing: 8) {
          Text(store.cursor.isEmpty ? "没有匹配的会话" : "正文和已加载的标题、路径中没有匹配项").foregroundStyle(.secondary)
          Button("清空搜索") { store.query = ""; searching = true }.buttonStyle(.link)
        }.padding(.vertical, 12)
      }
    }
  }
  private func submit(_ target: HistorySearch.Row?) {
    switch target {
    case .local(let id):
      guard let c = tabs.first(where: { $0.id == id }) else { return }
      store.choose(RecentEntry(Session(id: c.sessionID, title: c.title, cwd: c.cwd)), tab: c)
    case .recent(let id):
      guard let r = store.rows.first(where: { $0.id == id }), id != store.archivingID else { return }
      store.choose(r)
    case .history(let id, let archived):
      guard id != store.archivingID, let hit = history.pages[archived]?.hits.first(where: { $0.id == id })
      else { return }
      open(hit)
      return
    case nil: return // Keep editing if there are no results yet.
    }
    closeSearch()
  }
  func beginSearch() {
    (NSApp.keyWindow?.firstResponder as? MessageView)?.finishComposition()
    focus = 0
    choice = nil
    showSearch = true
    searching = true
  }
  func closeSearch(restoreFocus: Bool = true) {
    choice = nil
    store.query = ""
    searching = false
    showSearch = false
    guard restoreFocus, let chat = model.chat else { return }
    // The field editor relinquishes first responder when SwiftUI removes
    // the field. Restore the composer after that update has finished.
    DispatchQueue.main.async {
      guard !showSearch, model.chat === chat else { return }
      // A newly activated window may not yet be key. Only match the visible
      // editor for this exact conversation.
      let windows = NSApp.keyWindow.map { [$0] } ?? NSApp.windows.filter(\.isVisible)
      for window in windows {
        if let root = window.contentView, MessageView.focus(chat, in: root) { break }
      }
    }
  }
  func matches(_ title: String, _ cwd: String) -> Bool {
    store.query.isEmpty || title.localizedCaseInsensitiveContains(store.query)
      || cwd.localizedCaseInsensitiveContains(store.query)
  }
  @ViewBuilder func label(_ name: String) -> some View {
    Text(name).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
      .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 9).padding(.top, 13)
      .padding(.bottom, 4).accessibilityAddTraits(.isHeader)
  }
  private func sessionList<Content: View>(highlight: HistorySearch.Row?,
    @ViewBuilder content: @escaping () -> Content) -> some View {
    ScrollViewReader { proxy in
      ScrollView { content() }.scrollIndicators(.hidden)
        .onChange(of: highlight) { _, next in if let next { proxy.scrollTo(next) } }
    }
  }
  func row(_ entry: RecentEntry, _ c: Chat?, id: HistorySearch.Row, highlight: HistorySearch.Row?) -> some View {
    RecentRow(
      item: entry, query: store.query, isSearchResult: showSearch, chat: c,
      selected: highlight == nil && selected != nil && c?.id == selected,
      pinned: store.pins.contains(entry.id),
      unread: store.unread.contains(entry.id) || c.map { alerts[$0.id] != nil } == true,
      store: store, sessions: sessions, model: model
    ).equatable().searchRow(id, highlight: highlight)
  }
  var body: some View {
    let index = Dictionary(store.rows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    let opened = Dictionary(
      tabs.filter { $0.codex && !$0.sessionID.isEmpty }.map { ($0.sessionID, $0) },
      uniquingKeysWith: { a, _ in a })
    func included(_ entry: RecentEntry) -> Bool {
      guard entry.id != store.archivingID else { return false }
      let c = opened[entry.id]
      switch filter {
      case "运行中":
        return c?.running == true || ["active", "waitingOnApproval"].contains(entry.status)
      case "未读": return store.unread.contains(entry.id) || c.map { alerts[$0.id] != nil } == true
      default: return true
      }
    }
    let pinned = store.pins.compactMap { index[$0] }.filter {
      included($0) && matches($0.title, $0.cwd)
    }
    let recents = store.rows.filter {
      included($0) && !store.pins.contains($0.id) && matches($0.title, $0.cwd)
    }
    let local = tabs.filter { c in
      (!c.codex || c.sessionID != store.archivingID) && (!c.codex || c.sessionID.isEmpty
        || (index[c.sessionID] == nil
          && (c.running || c.id == selected || !c.draft.isEmpty || !c.photos.isEmpty
            || alerts[c.id] != nil)))
        && (filter == "全部" || (filter == "运行中" ? c.running : alerts[c.id] != nil))
        && matches(c.title, c.cwd)
    }
    let resultQuery = store.query
    let results = showSearch ? HistorySearch.Navigation(
      local: local.map(\.id), recent: pinned.map(\.id) + recents.map(\.id),
      pages: request != nil && history.query == request ? history.pages : [:],
      archiving: store.archivingID) : nil
    let highlight = searching ? results?.target(choice) : nil
    return VStack(spacing: 5) {
      HStack(spacing: 4) {
        if showSearch {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
          SessionSearchField(
            prompt: fullText && filter == "全部" ? (compact ? "搜索会话" : "搜索标题、路径和正文") : "搜索标题或路径",
            text: $store.query, focused: $searching,
            move: { if store.query == resultQuery { choice = results?.target(choice, step: $0) } },
            submit: { if store.query == resultQuery { submit(results?.target(choice)) } },
            cancel: { closeSearch() }
          ).frame(maxWidth: .infinity).help("用 ↑ ↓ 选择会话，回车打开，Esc 关闭搜索")
          Button { closeSearch() } label: {
            Image(systemName: "xmark.circle.fill").frame(width: 26, height: 28).contentShape(Rectangle())
          }.help("关闭搜索  Esc").accessibilityLabel("关闭搜索")
        } else {
          Image(systemName: "square.3.layers.3d").symbolVariant(.fill).symbolRenderingMode(.monochrome)
            .font(.system(size: 20, weight: .semibold)).foregroundStyle(.blue)
            .accessibilityHidden(true).padding(.trailing, 4)
          if !compact {
            Text("Tandem").font(.system(size: 20, weight: .bold))
              .foregroundStyle(.primary).lineLimit(1).minimumScaleFactor(0.80)
          }
          Spacer()
          Menu {
            Picker("筛选会话", selection: $filter) {
              ForEach(["全部", "运行中", "未读"], id: \.self) { Text($0).tag($0) }
            }.pickerStyle(.inline)
          } label: {
            Image(systemName: filter == "全部" ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
              .foregroundStyle(filter == "全部" ? Color.secondary : Color.blue).frame(width: 26, height: 28)
          }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("筛选会话 · " + filter)
            .accessibilityLabel("筛选会话").accessibilityValue(filter)
          Button(action: beginSearch) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).frame(width: 26, height: 28).contentShape(
              Rectangle())
          }.help("搜索会话  ⌘K").accessibilityLabel("搜索会话")
        }
        SidebarToggle(hidden: false, action: collapse)
      }.buttonStyle(.plain).font(.system(size: 14)).padding(.horizontal, 9).frame(height: 32)
      HStack(spacing: 4) {
        Button(action: newChat) {
          HStack(spacing: 10) {
            Image(systemName: "square.and.pencil").frame(width: 17)
            Text("新对话")
            Spacer()
            Text("⌘N").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
          }.padding(.leading, 9).frame(height: 32).contentShape(Rectangle())
        }.help("在主目录新建对话  ⌘N")
        Button(action: chooseFolder) {
          Image(systemName: "folder.badge.plus").foregroundStyle(.secondary)
            .frame(width: 32, height: 32).contentShape(Rectangle())
        }.help("选择文件夹新建对话  ⇧⌘N").accessibilityLabel("选择文件夹新建对话")
      }.buttonStyle(.plain).font(.system(size: 15, weight: .regular))
      sessionList(highlight: highlight) {
        LazyVStack(spacing: 1) {
          if !local.isEmpty {
            label("工作中")
            ForEach(local) { c in
              row(RecentEntry(Session(id: c.sessionID, title: c.title, cwd: c.cwd)), c,
                id: .local(c.id), highlight: highlight)
            }
          }
          if !pinned.isEmpty {
            label("置顶")
            ForEach(pinned) { r in row(r, opened[r.id], id: .recent(r.id), highlight: highlight) }
          }
          if store.query.isEmpty {
            label(filter == "全部" ? "最近活跃" : filter)
          } else if !recents.isEmpty {
            label("匹配的最近会话 · \(recents.count)")
          }
          ForEach(recents) { r in row(r, opened[r.id], id: .recent(r.id), highlight: highlight) }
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
                } else {
                  Text(filter == "全部" ? "暂无会话" : filter == "未读" ? "暂无未读会话" : "暂无运行中的会话")
                }
                if filter != "全部" {
                  Button("取消筛选") {
                    filter = "全部"
                    if showSearch { searching = true }
                  }.buttonStyle(.link)
                } else if !store.query.isEmpty {
                  Button("清空搜索") {
                    store.query = ""
                    searching = true
                  }.buttonStyle(.link)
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
      if model.saveError { Text("草稿保存失败").foregroundStyle(.red) }
      HStack(spacing: 4) {
        if compact {
          WeekButton(meter: model.meter).labelStyle(.iconOnly)
        } else {
          WeekButton(meter: model.meter)
        }
        Button {
          store.notificationError = nil
          store.completionAlerts.configure()
        } label: {
          Image(systemName: store.alertsAllowed ? "bell" : "bell.slash").frame(width: 26, height: 26)
        }.buttonStyle(.plain)
          .help(store.notificationError ?? (store.alertsAllowed ? "管理 macOS 通知" : "开启 macOS 后台完成通知"))
          .accessibilityLabel("macOS 后台完成通知")
        Button {
          sessions.present(.library, .codex)
        } label: {
          Image(systemName: "archivebox").frame(width: 26, height: 26)
        }
        .buttonStyle(.plain).help("已归档").accessibilityLabel("已归档会话")
        Button {
          NotificationCenter.default.post(name: Notification.Name("Tandem.openSettings"), object: nil)
        } label: {
          Image(systemName: "gearshape").frame(width: 26, height: 26)
        }.buttonStyle(.plain).help("设置  ⌘,").accessibilityLabel("设置")
      }.padding(.trailing, 6)
    }.padding(.horizontal, 10).padding(.top, 14).padding(.bottom, 12)
      .onChange(of: store.query) { _, _ in choice = nil }
      .onReceive(store.cancelSearch) { _ in
        if showSearch { closeSearch(restoreFocus: false) }
      }
      .onChange(of: request, initial: true) { _, next in
        archivedHit = nil
        history.start(next)
      }
      .onDisappear { history.stop() }
      .alert("恢复此会话？", isPresented: Binding(
        get: { archivedHit != nil }, set: { if !$0 { archivedHit = nil } }
      ), presenting: archivedHit) { hit in
        Button("取消", role: .cancel) {}
        Button("恢复并打开") { open(hit, confirmed: true) }
      } message: { hit in Text(verbatim: hit.title) }
      .alert("历史搜索", isPresented: Binding(
        get: { searchError != nil }, set: { if !$0 { searchError = nil } }
      )) { Button("好") { searchError = nil } } message: { Text(searchError ?? "") }
      .onChange(of: focus) { _, _ in if focus > 0 { beginSearch() } }
      .onAppear { if focus > 0 || !store.query.isEmpty { beginSearch() } }
  }
}
private extension RecentStore {
  func endSearch() {
    cancelSearch.send()
    // Collapsing the sidebar unmounts the field while retaining its query.
    if !query.isEmpty { query = "" }
  }
}

private extension Model {
  func beginConversation(in path: String, store: RecentStore) {
    var directory: ObjCBool = false
    guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path, isDirectory: &directory),
      directory.boolValue else {
      let alert = NSAlert()
      alert.messageText = "无法打开工作目录"
      alert.informativeText = path
      alert.runModal()
      return
    }
    (NSApp.keyWindow?.firstResponder as? MessageView)?.finishComposition()
    store.endSearch()
    newChat(in: path)
    focusComposer()
  }

  func focusComposer() {
    guard let chat, let window = NSApp.keyWindow else { return }
    DispatchQueue.main.async {
      guard self.chat === chat, window.isKeyWindow, window.attachedSheet == nil,
        let root = window.contentView else { return }
      _ = MessageView.focus(chat, in: root)
    }
  }
}

struct Desk: View {
  @ObservedObject var model: Model
  @StateObject private var sessions = Sessions()
  @StateObject private var store: RecentStore
  init(model: Model, index: RecentStore? = nil) {
    self.model = model
    _store = StateObject(wrappedValue: index ?? RecentStore())
  }
  @AppStorage("Tandem.recents.width") private var width = 290.0
  @AppStorage("Tandem.recents.visibility") private var visibility = 0
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var base: Double?
  @State private var search = 0
  @State private var previous = [UUID]()
  @State private var next = [UUID]()
  @State private var navigating: UUID?
  func navigate(_ forward: Bool) {
    guard let id = forward ? next.last : previous.last,
      let c = model.tabs.first(where: { $0.id == id })
    else { return }
    (NSApp.keyWindow?.firstResponder as? MessageView)?.finishComposition()
    navigating = id
    if forward {
      next.removeLast()
      if let current = model.chat { previous.append(current.id) }
    } else {
      previous.removeLast()
      if let current = model.chat { next.append(current.id) }
    }
    store.choose(RecentEntry(Session(id: c.sessionID, title: c.title, cwd: c.cwd)), tab: c)
  }
  func newChat() {
    model.beginConversation(in: NSHomeDirectory(), store: store)
  }
  func chooseFolder() {
    let panel = NSOpenPanel()
    panel.title = "选择新对话的工作目录"
    panel.prompt = "新建对话"
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    if let cwd = model.chat?.cwd, cwd.hasPrefix("/") {
      panel.directoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
    }
    if panel.runModal() == .OK, let url = panel.url {
      model.beginConversation(in: url.path, store: store)
    }
  }
  func searchConversations() {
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
  private func expireNotice(_ id: UUID) async {
    var remaining = 5
    while remaining > 0 && !Task.isCancelled {
      if !store.workspaceIsFront {
        // Keep the remaining reading time without a one-second wakeup
        // through the entire night. Check after AppKit's delegate callbacks.
        let center = NotificationCenter.default
        let changes = center.publisher(for: NSWindow.didBecomeKeyNotification)
          .merge(with: center.publisher(for: NSApplication.didBecomeActiveNotification),
            center.publisher(for: NSApplication.didUnhideNotification),
            center.publisher(for: NSWindow.didDeminiaturizeNotification))
          .map { _ in () }
          .receive(on: DispatchQueue.main)
        for await _ in changes.values {
          if store.workspaceIsFront { break }
        }
        continue
      }
      do { try await Task.sleep(for: .seconds(1)) } catch { return }
      if store.workspaceIsFront { remaining -= 1 }
    }
    if !Task.isCancelled { store.notices.removeAll { $0.id == id } }
  }
  var body: some View {
    GeometryReader { geo in
      let hidden = visibility == 0 ? geo.size.width < 940 : visibility < 0
      let side = min(width, max(216, geo.size.width - 540))
      HStack(spacing: 0) {
        if !hidden {
          Recents(
            model: model, sessions: sessions, store: store, selected: model.chat?.id,
            tabs: model.tabs, alerts: model.alerts, focus: $search, newChat: newChat, chooseFolder: chooseFolder,
            collapse: { visibility = -1 }, compact: side < 254
          )
          .frame(width: side - 20)
          .foregroundStyle(Color(nsColor: .labelColor).opacity(0.88))
          .background {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
              .fill(LinearGradient(colors: [
                Color.cyan.opacity(0.075), Color(nsColor: .textBackgroundColor).opacity(0.32),
                Color.cyan.opacity(0.045)
              ], startPoint: .topLeading, endPoint: .bottomTrailing))
              .surface(24)
              .shadow(color: .black.opacity(0.07), radius: 13, y: 5)
          }
          .padding(.horizontal, 10).padding(.top, 38).padding(.bottom, 10)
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
          .transition(.offset(x: -22).combined(with: .opacity))
          .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: hidden)
          .zIndex(1)
        }
        Group {
          if let chat = model.chat {
            ConversationShelf(model: model, selected: chat, collapsed: hidden)
              .disabled(chat.codex && store.archivingID == chat.sessionID)
              .overlay(alignment: .top) {
                if chat.codex && store.archivingID == chat.sessionID {
                  Text("正在归档…").font(.callout).padding(8).background(.regularMaterial, in: Capsule())
                    .padding(.top, 48)
                }
              }
          } else {
            welcome(hidden: hidden)
          }
        }
        .overlay(alignment: .top) {
          if let note = store.notices.first {
            HStack(spacing: 5) {
              Button {
                store.openNotice(note.chatID)
              } label: {
                HStack(spacing: 6) {
                  let done = note.result.status == "completed"
                  Image(systemName: done ? "checkmark" : "exclamationmark.circle")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(done ? Color.green : Color.orange)
                  if note.chatID != model.chat?.id {
                    Text(verbatim: note.title).lineLimit(1).truncationMode(.tail)
                      .frame(maxWidth: 170, alignment: .leading).fixedSize()
                  }
                  Text(done ? "回复完成" : note.result.label).lineLimit(1).layoutPriority(1)
                }.contentShape(Rectangle())
              }
              Button { store.notices.removeAll { $0.id == note.id } } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .medium))
                  .foregroundStyle(.secondary).frame(width: 22, height: 22).contentShape(Rectangle())
              }.help("关闭提示").accessibilityLabel("关闭提示")
            }.buttonStyle(.plain).font(.system(size: 12, weight: .medium))
              .padding(.leading, 12).padding(.trailing, 4).padding(.vertical, 4)
              .background {
                Capsule().fill(Color(nsColor: .textBackgroundColor).opacity(0.72))
                  .surface(15)
                  .shadow(color: .black.opacity(0.055), radius: 5, y: 2)
              }
              .padding(.top, 54).id(note.id)
              .task(id: note.id) { await expireNotice(note.id) }
          }
        }
      }.background {
        // A continuous window canvas avoids a vertical edge behind the floating panel.
        ZStack {
          Color(nsColor: .textBackgroundColor)
          RadialGradient(colors: [.blue.opacity(hidden ? 0.08 : 0.22), .clear],
            center: .topLeading, startRadius: 0, endRadius: 470)
          RadialGradient(colors: [.cyan.opacity(hidden ? 0.04 : 0.13), .clear],
            center: .bottomLeading, startRadius: 0, endRadius: 430)
          RadialGradient(colors: [.indigo.opacity(0.10), .clear],
            center: .topTrailing, startRadius: 0, endRadius: 340)
        }.allowsHitTesting(false)
      }.overlay(alignment: .topLeading) {
        ZStack {
          if hidden {
            SidebarToggle(hidden: true) { visibility = 1 }
              .background {
                Circle().fill(Color(nsColor: .textBackgroundColor).opacity(0.55))
                  .surface(18)
                  .shadow(color: .black.opacity(0.09), radius: 8, y: 3)
              }
              .padding(.leading, 90).padding(.top, 8)
              .transition(.offset(x: -8).combined(with: .opacity))
          }
        }.animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: hidden)
      }
      .background {
          HStack {
            Button("上一会话") { navigate(false) }.keyboardShortcut("[", modifiers: .command)
              .disabled(previous.isEmpty)
            Button("下一会话") { navigate(true) }.keyboardShortcut("]", modifiers: .command)
              .disabled(next.isEmpty)
            Button("新对话") { newChat() }.keyboardShortcut("n")
            Button("搜索会话", action: searchConversations).keyboardShortcut("k")
            Button("刷新") { store.refresh() }.keyboardShortcut("r")
          }.frame(width: 0, height: 0).opacity(0).allowsHitTesting(false).accessibilityHidden(true)
      }
    }.frame(minWidth: 760, minHeight: 480).background(Color(nsColor: .textBackgroundColor))
      .ignoresSafeArea()
      .environment(\.locale, Locale(identifier: "zh_CN"))
      .onAppear {
        sessions.recent = store
        store.start(
          model,
          network: model.storage.lastPathComponent == "workspace.plist"
            && !CommandLine.arguments.contains("--check"))
      }
      .onDisappear { store.stop() }
      #if !LEGACY_WORKSPACE
        .onReceive(model.commands) { command in
          switch command {
          case .newChat: newChat()
          case .chooseFolder: chooseFolder()
          case .search: searchConversations()
          case .focusComposer:
            store.endSearch()
            model.focusComposer()
          }
        }
      #endif
      .onChange(of: model.chat?.id) { old, current in
        defer { navigating = nil }
        guard let current, current != navigating else { return }
        if let old, model.tabs.contains(where: { $0.id == old }) {
          previous.append(old)
          previous = Array(previous.suffix(50))
        }
        next.removeAll()
      }
      .onChange(of: model.tabs.map(\.id)) { _, ids in
        previous.removeAll { !ids.contains($0) }
        next.removeAll { !ids.contains($0) }
        Timeline.trim(Set(ids))
        store.observe(model.tabs)
      }
      .alert("归档失败", isPresented: Binding(
        get: { sessions.archiveError != nil },
        set: { if !$0 { sessions.archiveError = nil } }
      )) {
        Button("好") { sessions.archiveError = nil }
      } message: {
        Text(sessions.archiveError ?? "")
      }
      .sheet(item: $sessions.selection) { item in
        SessionSheet(item: item, sessions: sessions, model: model)
      }
  }
}
