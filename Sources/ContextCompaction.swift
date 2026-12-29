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

// Only the client that submitted a prompt can request maintenance. A restored
// window, a remote turn or compaction itself has no local pendingUser.
@MainActor final class ContextCompaction {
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
      @MainActor func eligible() -> Bool {
        !Task.isCancelled && observers[chat.id] != nil && chat.rpc === source && source.connected
          && !id.isEmpty && chat.sessionID == id && chat.lastTurnID == turn && chat.ready
          && chat.attached && !chat.ended && !chat.running && !chat.archiving && !chat.loadingOlder
          && !chat.requiresAccountConfirmation && !chat.changingConnection && chat.link == .normal
          && chat.lastStatus == "completed" && chat.requests.isEmpty && !chat.hasDraft
          && chat.workspace?.workspaceSuspended != true && reached(chat)
      }
      guard eligible() else { return }
      // Never resume a detached thread or use a second writer. Check the
      // daemon as well as local state before requesting a maintenance turn.
      let params: JSON = ["threadId": id]
      guard let thread = try? await source.call("thread/read", params, timeout: 5).obj("thread"),
        thread.str("id") == id, thread.obj("status").str("type") == "idle", eligible() else { return }
      #if !LEGACY_SETTINGS
        chat.automaticCompaction = true
      #endif
      chat.lastStatus = ""
      chat.running = true
      // The empty RPC response acknowledges dispatch, not completion.
      // The normal turn events own the task once the server supplies its ID.
      @MainActor func awaitingStart() -> Bool {
        chat.rpc === source && !chat.ended && chat.running && chat.activeTurn.isEmpty
          && chat.pendingUser == nil && chat.lastTurnID == turn
      }
      do {
        _ = try await source.call("thread/compact/start", params, timeout: 8)
        guard awaitingStart() else { return }
        try await Task.sleep(for: .seconds(5))
      } catch {
        // Older servers may reject this method. Never retry a write.
      }
      guard awaitingStart() else { return }
      chat.running = false
      #if !LEGACY_SETTINGS
        chat.automaticCompaction = false
      #endif
      chat.stopping = false
      chat.lastStatus = "completed"
      chat.scheduleWriterRelease()
    }
  }
}
