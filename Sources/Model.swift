import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
#if !WORKSPACE_TEST
import AppKit
import Combine
import SwiftUI

@MainActor final class Model: ObservableObject {
  // The menu belongs to the app host. The current Desk (including a live
  // reload) owns the search field, composer and sidebar state.
  enum Command {
    case newChat, chooseFolder, search, focusComposer, goBack, goForward
    case findInChat, findNext, findPrevious
  }
  // The navigation stacks live with Desk. AppKit asks for their current
  // availability whenever it validates the menu or a key equivalent.
  var canGoBack = false
  var canGoForward = false
  let commands = PassthroughSubject<Command, Never>()
  let didReadChat = PassthroughSubject<Chat, Never>()
  weak var workspaceWindow: NSWindow?
  // An inactive window may still be visible on a second display. Only
  // suspend presentation when the workspace itself has gone away.
  @Published private(set) var workspaceSuspended = false
  func setWorkspaceSuspended(_ suspended: Bool) {
    guard workspaceSuspended != suspended else { return }
    workspaceSuspended = suspended
    meter.setSuspended(suspended)
  }
  var workspaceIsFront: Bool {
    guard !workspaceSuspended, let window = workspaceWindow else { return false }
    return NSApp.isActive && window.isKeyWindow && window.isVisible && !window.isMiniaturized
  }
  @Published var selected: Engine = .codex
  @Published var snapshots: [Engine: Snapshot] = [:]
  @Published var errors: [Engine: String] = [:]
  @Published var busy: Set<Engine> = []
  @Published var query = ""
  @Published var chat: Chat?
  @Published var tabs = [Chat]()
  @Published var alerts = [UUID: String]()
  @Published var saveError = false
  @Published var workspaceRecovery: URL?
  let meter = Meter()
  var storage = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
    "Library/Application Support/Tandem/workspace.plist")
  lazy var readingStore = ReadingStore(storage)
  lazy var workspaceFile = WorkspaceFile(storage)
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
        guard let self, !self.workspaceSuspended else { return }
        self.chat?.reconcile(force: true)
      }
    meter.start()
    restore()
    // The sidebar owns the single read-only index and hover connection.
  }
}

#endif

// Bookmarks are independent of the open-tab list. A Codex conversation can
// leave the workspace and be reopened later from the sidebar. Keep only
// stable IDs and an offset in points. Never serialize lines or preview text.
@MainActor final class ReadingStore {
  struct Position: Codable {
    let row: String
    let offset: Double
    var touched = Date()
    var valid: Bool {
      offset.isFinite && (-512...10_000_000).contains(offset)
        && row.utf8.count <= 1024
        && (row.hasPrefix("a/") || row.hasPrefix("m/") || row.hasPrefix("generated/") || row.hasPrefix("ui/"))
    }
  }
  let file: URL
  private var entries = [String: Position]()
  // A user may scroll within a pending prompt while the server assigns
  // its ID. Keep this intent separate from the durable bookmark file.
  private var provisional = [String: Position]()
  private var loaded = false
  private var dirty = false
  private var deadline = ContinuousClock.now
  private var writer: Task<Void, Never>?
  private static let limit = 256
  private var enabled: Bool {
    UserDefaults.standard.object(forKey: "Tandem.restoreReading") as? Bool ?? true
  }

  init(_ workspace: URL) {
    file = workspace.deletingPathExtension().appendingPathExtension("reading.plist")
  }

  // A missing bookmark file is normal. Never follow a link, try to read a
  // pipe on the UI thread, or overwrite a different kind of filesystem item.
  private func fileSize() throws -> off_t? {
    var info = stat()
    guard lstat(file.path, &info) == 0 else {
      if errno == ENOENT { return nil }
      throw CocoaError(.fileReadUnknown)
    }
    guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw CocoaError(.fileReadUnknown) }
    return info.st_size
  }

  private func load() {
    guard !loaded else { return }
    loaded = true
    guard let size = try? fileSize(),
      size <= 2_000_000, let bytes = try? Data(contentsOf: file),
      let saved = try? PropertyListDecoder().decode([String: Position].self, from: bytes),
      saved.count <= Self.limit else { return }
    entries = saved.filter { $0.key.utf8.count <= 512 && $0.value.valid }
  }

  func position(_ key: String, includingProvisional: Bool = false) -> Position? {
    guard enabled, !key.isEmpty else { return nil }
    load()
    if includingProvisional, let local = provisional[key] { return local }
    return entries[key]
  }

  func set(_ mark: Position?, for key: String, provisional isLocal: Bool = false) {
    guard enabled, !key.isEmpty, key.utf8.count <= 512, mark?.valid != false else { return }
    load()
    if isLocal {
      provisional[key] = mark
      if provisional.count > Self.limit, let oldest = provisional.min(by: { $0.value.touched < $1.value.touched }) {
        provisional[oldest.key] = nil
      }
    } else if !provisional.isEmpty { provisional[key] = nil }
    let position = isLocal ? nil : mark
    guard entries[key]?.row != position?.row || entries[key]?.offset != position?.offset else { return }
    entries[key] = position
    if entries.count > Self.limit, let oldest = entries.min(by: { $0.value.touched < $1.value.touched }) {
      entries[oldest.key] = nil
    }
    dirty = true
    deadline = .now.advanced(by: .milliseconds(700))
    guard writer == nil else { return }
    // One sleeper per scroll burst, not one new task per wheel event.
    writer = Task { [weak self] in
      while let due = self?.deadline {
        do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
        guard !Task.isCancelled, let self else { return }
        if self.deadline > .now { continue }
        self.writer = nil
        self.flush()
        return
      }
    }
  }

  func flush() {
    guard dirty, enabled else { return }
    do {
      _ = try fileSize()
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
        withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let bytes = try PropertyListEncoder().encode(entries)
      try bytes.write(to: file, options: .atomic)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
      dirty = false
    } catch {
      // A transient cache failure must never block saving a draft or quitting.
      // Leave dirty set so the workspace's next save retries this write.
    }
  }

  @discardableResult func clear() -> Bool {
    // Never recursively delete a directory. Keep the in-memory positions
    // and pending edits intact if the file cannot be removed.
    do {
      if try fileSize() != nil, unlink(file.path) != 0, errno != ENOENT { return false }
    } catch { return false }
    writer?.cancel()
    writer = nil
    loaded = true
    entries.removeAll()
    provisional.removeAll()
    dirty = false
    return true
  }
}
