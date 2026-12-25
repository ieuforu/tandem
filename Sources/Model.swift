import AppKit
import Combine
import SwiftUI

@MainActor final class Model: ObservableObject {
  @Published var selected: Engine = .codex
  @Published var snapshots: [Engine: Snapshot] = [:]
  @Published var errors: [Engine: String] = [:]
  @Published var busy: Set<Engine> = []
  @Published var query = ""
  @Published var chat: Chat?
  @Published var tabs = [Chat]()
  @Published var alerts = [UUID: String]()
  @Published var saveError = false
  let meter = Meter()
  var storage = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
    "Library/Application Support/Tandem/workspace.plist")
  var pendingSave: Task<Void, Never>?
  var watchers = [UUID: AnyCancellable]()
  func leave() {
    chat = nil
    query = ""
    scheduleSave()
    if snapshots[selected]?.sessions != nil { refresh(selected, list: true) }
  }
  func refresh(_ e: Engine, list: Bool = false) {
    guard busy.insert(e).inserted else { return }
    errors[e] = nil
    Task {
      defer { busy.remove(e) }
      do {
        var snap = try await Task.detached { try Bridge.run(e, list: list) }.value
        if !list { snap.sessions = snapshots[e]?.sessions }
        snapshots[e] = snap
      } catch {
        errors[e] = error.localizedDescription
        if !list { snapshots[e] = nil }
      }
    }
  }
  private var wakeObserver: AnyCancellable?
  func start() {
    wakeObserver = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
      .receive(on: DispatchQueue.main).sink { [weak self] _ in
        self?.chat?.reconcile(force: true)
      }
    meter.start()
    restore()
    // The sidebar owns the single read-only index and hover connection.
  }
}
