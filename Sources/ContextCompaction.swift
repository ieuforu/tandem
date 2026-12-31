import Combine
import Foundation
#if LIVE
  @testable import TandemCore
#endif

enum CompactionPolicy {
  static let key = "Tandem.context.compactPercent"
  static let standard = 75
  static let thresholds = [60, 70, 75, 80, 90]

  static func reached(used: Int?, capacity: Int?, defaults: UserDefaults) -> Bool {
    let threshold = defaults.object(forKey: key) as? Int ?? standard
    guard thresholds.contains(threshold), let used, let capacity, capacity > 0, used >= 0 else {
      return false
    }
    return Double(used) / Double(capacity) >= Double(threshold) / 100
  }
}

// Only the client that submitted a prompt can request automatic maintenance. A restored
// window, a remote turn or compaction itself has no local pendingUser.
@MainActor final class ContextCompaction {
  #if LEGACY_CONTEXT_DETAILS
    private static var requesting = Set<Data>()
  #endif
  private var tabs: AnyCancellable?
  private var observers = [UUID: Set<AnyCancellable>]()
  private let defaults: UserDefaults

  init(_ model: Model, defaults: UserDefaults = .standard) {
    self.defaults = defaults
    tabs = model.$tabs.sink { [weak self] chats in
      self?.observe(chats)
    }
  }

  private func observe(_ chats: [Chat]) {
    let ids = Set(chats.map(\.id))
    observers = observers.filter { ids.contains($0.key) }
    for chat in chats where chat.codex && observers[chat.id] == nil {
      var watch = Set<AnyCancellable>()
      var measuredTurn = ""
      chat.$contextUsed.dropFirst().sink { [weak chat] _ in
        guard let chat, chat.running, chat.pendingUser != nil else { return }
        measuredTurn = chat.activeTurn
      }.store(in: &watch)
      chat.$running.removeDuplicates().dropFirst().sink { [weak self, weak chat] running in
        defer { measuredTurn = "" }
        // @Published fires before clearTurn discards the pending prompt.
        guard !running, let self, let chat, chat.pendingUser != nil,
          !measuredTurn.isEmpty, measuredTurn == chat.lastTurnID, chat.lastStatus == "completed",
          !chat.stopping, chat.requests.isEmpty, reached(chat) else { return }
        schedule(chat, turn: measuredTurn)
      }.store(in: &watch)
      observers[chat.id] = watch
    }
  }

  private func reached(_ chat: Chat) -> Bool {
    CompactionPolicy.reached(used: chat.contextUsed, capacity: chat.contextMax, defaults: defaults)
  }

  private func schedule(_ chat: Chat, turn: String) {
    let id = chat.sessionID
    Task { [weak self, weak chat, weak source = chat.rpc] in
      // Let a queued follow-up or a phone handoff take precedence.
      try? await Task.sleep(for: .seconds(1))
      guard let self, let chat, let source else { return }
      _ = await Self.request(chat) {
        observers[chat.id] != nil && chat.rpc === source && chat.sessionID == id
          && chat.lastTurnID == turn && chat.lastStatus == "completed" && !chat.hasDraft && reached(chat)
      }
    }
  }

  private static func blocked(_ chat: Chat) -> String? {
    if !chat.codex { return "仅支持 Codex 会话" }
    if chat.requiresAccountConfirmation { return "请先确认当前账号" }
    if chat.sessionID.isEmpty { return "请先发送一条消息" }
    if chat.running || chat.stopping || !chat.activeTurn.isEmpty || chat.pendingUser != nil
      || !chat.requests.isEmpty { return "请等待当前任务结束" }
    if chat.lastStatus == "unknown" { return "请先确认上次任务的状态" }
    if chat.ended || chat.archiving || chat.loadingOlder || chat.changingConnection
      || chat.link != .normal || chat.workspace?.workspaceSuspended == true {
      return "会话暂不可用，请稍后再试"
    }
    if !chat.ready || !chat.attached || !chat.rpc.connected { return "请在已连接的会话中压缩" }
    return nil
  }

  #if !LEGACY_COMPACTION
  static func manualBlock(_ chat: Chat) -> String? {
    if let reason = blocked(chat) { return reason }
    if let model = chat.workspace, model.chat !== chat { return "当前会话已切换" }
    if !chat.photos.isEmpty { return "请先处理草稿中的图片" }
    #if !LEGACY_IMAGE_IMPORT_QUEUE
      if chat.importingImages { return "请等待图片导入完成" }
    #endif
    #if !LEGACY_MESSAGE_QUEUE
      if !chat.queuedMessages.isEmpty || chat.checkingQueue { return "请先处理排队消息" }
    #endif
    #if !LEGACY_SUPPLEMENT
      if chat.awaitingSupplement { return "请等待补充消息发送完成" }
    #endif
    return nil
  }

  static func manual(_ chat: Chat, draft: String) async -> String? {
    await manualRequest(chat, command: draft)
  }

  static func fromPanel(_ chat: Chat) async -> String? {
    await manualRequest(chat, command: nil)
  }

  // Only a slash command owns the editor text. The panel never consumes
  // or restores a draft, even when it happens to contain "/compact".
  private static func manualRequest(_ chat: Chat, command: String?) async -> String? {
    if let reason = manualBlock(chat) { return reason }
    let model = chat.workspace, draft = command ?? chat.draft
    return await request(chat, command: command, reportTimeout: true) {
      chat.workspace === model && manualBlock(chat) == nil && chat.draft.utf8.elementsEqual(draft.utf8)
    }
  }
  #endif

  // Never resume a detached thread or use a second writer. The phone may
  // have taken over while the user was choosing the command.
  private static func request(_ chat: Chat, command: String? = nil, reportTimeout: Bool = false,
    eligible: () -> Bool
  ) async -> String? {
    let source = chat.rpc, id = chat.sessionID, turn = chat.lastTurnID, account = chat.meter?.account
    let changed = "会话或草稿已变化，未开始压缩"
    guard !Task.isCancelled, blocked(chat) == nil, eligible() else { return changed }
    let key = Data(id.utf8)
    #if LEGACY_CONTEXT_DETAILS
      guard requesting.insert(key).inserted else { return "正在确认会话状态…" }
      defer { requesting.remove(key) }
    #else
      guard Chat.pendingCompactions.insert(key).inserted else { return "正在确认会话状态…" }
      defer { Chat.pendingCompactions.remove(key) }
    #endif
    let params: JSON = ["threadId": id]
    guard let thread = try? await source.call("thread/read", params, timeout: 5).obj("thread"),
      thread.str("id").utf8.elementsEqual(id.utf8) else { return "无法确认会话状态，未开始压缩" }
    guard !Task.isCancelled, chat.rpc === source, chat.sessionID.utf8.elementsEqual(id.utf8),
      chat.lastTurnID.utf8.elementsEqual(turn.utf8),
      chat.meter?.account == account, blocked(chat) == nil, eligible() else { return changed }
    guard thread.obj("status").str("type") == "idle" else { return "会话尚未空闲，请稍后再试" }

    let previous = chat.lastStatus
    if command != nil { chat.draft = "" }
    #if !LEGACY_SETTINGS
      chat.automaticCompaction = true
    #endif
    chat.lastStatus = ""
    chat.running = true
    // Once a turn ID arrives, ordinary turn events own completion and stop.
    @MainActor func awaitingStart() -> Bool {
      chat.rpc === source && !chat.ended && chat.sessionID == id && chat.running
        && chat.activeTurn.isEmpty && chat.pendingUser == nil && chat.lastTurnID == turn
    }
    @MainActor func reset() {
      chat.running = false
      #if !LEGACY_SETTINGS
        chat.automaticCompaction = false
      #endif
      chat.stopping = false
      chat.lastStatus = previous
      chat.scheduleWriterRelease()
    }
    do {
      _ = try await source.call("thread/compact/start", params, timeout: 8)
    } catch {
      guard awaitingStart() else { return nil }
      reset()
      let reason = error is RPCTimeout ? "压缩请求超时，请先检查会话状态" : "未能开始压缩，请检查 Codex 连接"
      if let command {
        let restore = !chat.hasDraft && !chat.requiresAccountConfirmation
        if restore { chat.draft = command }
        // Only a restored command in the active tab can rely on the slash menu.
        let inactive = chat.workspace.map { $0.chat !== chat || $0.workspaceSuspended } ?? false
        if (!restore || inactive) && chat.error.isEmpty { chat.error = reason }
      }
      return reason
    }
    // Acknowledgement can precede turn/started. Do not let a disappearing
    // command menu cancel the grace period, and never retry the write.
    if awaitingStart() {
      Task {
        try? await Task.sleep(for: .seconds(5))
        guard awaitingStart() else { return }
        reset()
        if reportTimeout && chat.error.isEmpty { chat.error = "未收到压缩开始确认，请检查会话状态" }
      }
    }
    return nil
  }
}
