import Combine
import SwiftUI

#if LIVE
  @testable import TandemCore
#endif

// Handle commands only in this field's editor. AppKit's input method gets
// first use of ↑, ↓, Return and Escape while choosing a candidate.
struct SessionSearchField: NSViewRepresentable {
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
      if !chat.historyCursor.isEmpty && !finder.query.isEmpty {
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

extension Model {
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
  private func finishOpening(_ path: String, available: Bool, store: RecentStore) {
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

  func focusComposer(automatic: Bool = false, when allowed: @escaping @MainActor () -> Bool = { true }) {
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
        if automatic, !Timeline.canResumeFocus(chat, in: window) { continue }
        if MessageView.focus(chat, in: root) { break }
      }
    }
  }
}

// Observe every selection, including multiple commands in one SwiftUI
// transaction. View-level onChange can coalesce A → B → C into A → C.
@MainActor private final class DeskNavigation {
  private(set) var history = ConversationHistory()
  let sidebarKeys = SidebarKeys()
  let search = HistoryLookup()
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
          let open = model.tabs.filter { available($0, store) && SidebarKeys.eligible($0, in: model) }
          guard let id = self.history.numbered(number, in: open.map(\.id)) else { return nil }
          return open.first { $0.id == id }
        }
      #endif
    #endif
    // A collapsed sidebar has no subscribers of its own.
    store.archiveChanged.sink { [weak self] change in
      self?.search.archiveChanged(change.id, archived: change.archived)
    }.store(in: &observers)
    store.accountDidChange.sink { [weak self, weak model, weak store] _ in
      guard let self, let model else { return }
      model.cancelProjectCheck()
      // The currently displayed tab and its draft belong to the old login.
      // Leave them untouched, but don't seed the new Back stack with it.
      let retained = Set(model.tabs.filter { $0.codex }.map(\.id))
      #if !LEGACY_PROJECT_TABS
        model.previousLoginTabs = retained
      #endif
      self.sidebarKeys.resetAccount()
      self.history.resetAccount(excluding: retained)
      self.updateMenu(model)
      store?.endSearch()
      self.search.stop()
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
  func stop() {
    sidebarKeys.stop()
    search.stop()
    observers.removeAll()
  }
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
    model.focusComposer(automatic: true)
    return true
  }
}

// The shelf keeps several hosting views mounted. Only the selected page presents
// notices, and only the pill subscribes to timer, hover and window events.
struct ReplyNotices: View {
  let model: Model
  let store: RecentStore
  let page: UUID?
  private var motion = InterfaceMotion()
  // nil is an unmounted or inactive page. An empty group is a visible page
  // waiting for a new reply.
  @State private var group: [RecentStore.Notice]?

  var body: some View {
    ZStack {
      if let group, let first = group.first {
        NoticePill(store: store, first: first, group: group, current: page)
          .transition(motion.slide(y: 5))
      }
    }
    .onReceive(model.$chat.map { $0?.id }.removeDuplicates().combineLatest(store.$notices)) { id, notes in
      let next = id == page ? RecentStore.noticeGroup(notes) : nil
      guard next?.map(\.id) != group?.map(\.id) else { return }
      // Changing pages or updating a batch in place should not replay its entrance.
      if let next, let group, next.isEmpty != group.isEmpty {
        withAnimation(next.isEmpty ? motion.feedback : motion.movement) { self.group = next }
      } else { group = next }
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
          .modifier(ControlHighlight(shape: Circle()))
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
  private var motion = InterfaceMotion()
  @State private var base: Double?
  @State private var search = 0
  @State private var navigation = DeskNavigation()
  @State private var onboarding = false
  @AppStorage(FirstRun.folder) private var defaultDirectory = NSHomeDirectory()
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
    model.beginConversation(in: FirstRun.directory(), store: store)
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
        Text("新对话会在\(FirstRun.label(defaultDirectory))中打开。")
          .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(defaultDirectory)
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
  private func sidebar<Content: View>(hidden: Bool, width: CGFloat, @ViewBuilder content: () -> Content) -> some View {
    // The shelf takes its final width immediately. Its reading column
    // follows the same spring without animating TextKit layout.
    ZStack(alignment: .leading) {
      if !hidden { content().transition(motion.panelTransition(from: .leading)) }
    }
    .animation(motion.panel, value: hidden)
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
            layout: projectLayout, keys: navigation.sidebarKeys, history: navigation.search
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
            ConversationShelf(model: model, selected: chat, collapsed: hidden, sidebarWidth: side, finding: showingFind,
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
              .transition(motion.slide(x: -8))
          }
        }.animation(motion.panel, value: hidden)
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
        if Bundle.main.bundleIdentifier == "local.tandem.viewer",
          !CommandLine.arguments.contains("--check"), model.storage.lastPathComponent == "workspace.plist",
          model.tabs.isEmpty, FirstRun.shouldPresent(storage: model.storage) {
          onboarding = true
        }
        sessions.recent = store
        navigation.start(model, store: store)
        store.start(
          model,
          network: model.storage.lastPathComponent == "workspace.plist"
            && !CommandLine.arguments.contains("--check"))
      }
      .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)
        .merge(with: NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification),
          NotificationCenter.default.publisher(for: NSMenu.didEndTrackingNotification))) { _ in
        navigation.sidebarKeys.syncModifiers()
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
      .onReceive(NotificationCenter.default.publisher(for: FirstRun.show)) { _ in
        if sessions.selection == nil { onboarding = true }
      }
      .sheet(isPresented: $onboarding, onDismiss: {
        UserDefaults.standard.set(true, forKey: FirstRun.finished)
      }) {
        Onboarding(store: store)
      }
      .sheet(item: $sessions.selection) { item in
        SessionSheet(item: item, sessions: sessions, model: model)
      }
  }
}
