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
  func show(_ row: Session? = nil) {
    if let row, let c = tabs.first(where: { $0.engine == selected && $0.sessionID == row.id }) {
      focus(c)
      return
    }
    var dir = row?.cwd ?? ""
    if dir.isEmpty {
      let panel = NSOpenPanel()
      panel.canChooseFiles = false
      panel.canChooseDirectories = true
      panel.allowsMultipleSelection = false
      panel.prompt = "选择工作目录"
      guard panel.runModal() == .OK, let path = panel.url?.path else { return }
      dir = path
    }
    var isDir: ObjCBool = false
    guard dir.hasPrefix("/"), FileManager.default.fileExists(atPath: dir, isDirectory: &isDir),
      isDir.boolValue
    else {
      errors[selected] = "会话的工作目录不存在，无法在此目录运行。"
      return
    }
    let next = Chat(selected, row, dir)
    register(next)
    focus(next)
  }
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
