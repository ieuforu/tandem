import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
#if !WORKSPACE_TEST
import AppKit
import Combine
import Network
import SwiftUI

// The sidebar can include sessions that do not have a Chat yet. Menu
// validation must never open one just to ask for its title.
@MainActor protocol NumberedSidebar: AnyObject {
  func item(_ number: Int) -> (title: String, cwd: String, selected: Bool)?
  func select(_ number: Int)
}

@MainActor final class Model: ObservableObject {
  // The menu belongs to the app host. The current Desk (including a live
  // reload) owns the search field, composer and sidebar state.
  enum Command {
    case newChat, chooseFolder, search, focusComposer, goBack, goForward
    case newProjectChat, adjacentTab(forward: Bool)
    case numberedTab(Int)
    case findInChat, findNext, findPrevious
    case inspector(InspectorTab)
  }
  // The navigation stacks live with Desk. AppKit asks for their current
  // availability whenever it validates the menu or a key equivalent.
  var canGoBack = false
  var canGoForward = false
  // The sidebar owns the current account and pending archive exclusions.
  var adjacentTab: (@MainActor (Bool) -> Chat?)?
  var numberedTab: (@MainActor (Int) -> Chat?)?
  weak var numberedSidebar: (any NumberedSidebar)?
  // Keep this across Desk reloads. Even an empty page can own a live
  // connection to the login that created it.
  var previousLoginTabs = Set<UUID>() {
    didSet {
      for tab in tabs where previousLoginTabs.contains(tab.id) && !oldValue.contains(tab.id) {
        tab.invalidateLogin()
      }
    }
  }
  let commands = PassthroughSubject<Command, Never>()
  // A Finder event can arrive before Desk exists, including during a
  // developer reload. Consume each batch only once the workspace is ready.
  struct FolderRequest: Sendable {
    let id = UUID()
    let urls: [URL]
    let selection: UUID?
  }
  @Published var incomingFolders: FolderRequest?
  // A system click can launch the app before Desk and the sidebar exist.
  let launchNotification = CurrentValueSubject<[String: String]?, Never>(nil)
  let didReadChat = PassthroughSubject<Chat, Never>()
  weak var workspaceWindow: NSWindow?
  // An inactive window may still be visible on a second display. Only
  // suspend presentation when the workspace itself has gone away.
  @Published private(set) var workspaceSuspended = false
  let backgroundDeltas = BackgroundDeltas()
  func setWorkspaceSuspended(_ suspended: Bool) {
    guard workspaceSuspended != suspended else { return }
    if suspended {
      chat?.pauseQueue()
      projectCheck.cancel()
    } else {
      // FeedScroll resumes synchronously from the suspension publisher.
      chat?.revealText()
    }
    workspaceSuspended = suspended
    meter.setSuspended(suspended)
    if !suspended && checkOnReveal {
      checkOnReveal = false
      checkVisibleSession()
    }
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
  @Published private(set) var slowProjectPath: String?
  lazy var projectCheck = ProjectFolderCheck { [weak self] in self?.slowProjectPath = $0 }
  @Published var chat: Chat? {
    willSet {
      if newValue !== chat {
        chat?.pauseQueue()
        projectCheck.cancel()
        if !workspaceSuspended { newValue?.revealText() }
      }
    }
  }
  @Published var tabs = [Chat]()
  @Published var alerts = [UUID: String]()
  @Published var saveError = false
  @Published var workspaceRecovery: URL? {
    didSet {
      WorkspaceRecoveryHint(storage).update(from: oldValue, to: workspaceRecovery)
    }
  }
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
        var snap: Snapshot
        if e == .codex && SharedCodexHost.enabled {
          let rpc = RPC()
          defer { rpc.close() }
          try await rpc.connect(.codex, cwd: NSHomeDirectory())
          snap = Snapshot(info: "Codex 官方后台服务", canList: true, sessions: nil)
          if list {
            let result = try await rpc.call("thread/list", [
              "limit": 50, "sortKey": "updated_at", "currentAccountOnly": true,
            ])
            snap.sessions = try Bridge.parse(.codex, reply: result)
          }
        } else {
          snap = try await Task.detached { try Bridge.run(e, list: list) }.value
        }
        if !list { snap.sessions = snapshots[e]?.sessions }
        snapshots[e] = snap
      } catch {
        errors[e] = error.localizedDescription
        if !list { snapshots[e] = nil }
      }
    }
  }
  private var wakeObserver: AnyCancellable?
  private var pathObserver: AnyCancellable?
  private var receivedPath = false
  private var checkOnReveal = false
  private var connectionCheck: Task<Void, Never>?

  // Never open an idle background tab. A running shared turn can finish
  // from the phone even while the Mac window is hidden.
  private func checkVisibleSession() {
    guard let chat, !chat.running, !previousLoginTabs.contains(chat.id) else { return }
    if workspaceSuspended { checkOnReveal = true; return }
    chat.reconcile(force: true)
  }

  enum ConnectionEvent { case wake, path(available: Bool) }
  func connectionChanged(_ event: ConnectionEvent) {
    if case .path(let available) = event {
      // The monitor always reports its initial path, even at cold launch.
      defer { receivedPath = true }
      guard receivedPath, available else { return }
    }
    connectionCheck?.cancel()
    connectionCheck = Task { [weak self] in
      // Wake, Wi-Fi and VPN callbacks frequently describe a single change.
      do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
      guard let self, !Task.isCancelled else { return }
      self.connectionCheck = nil
      self.checkVisibleSession()
      for tab in self.tabs where tab.running && !self.previousLoginTabs.contains(tab.id) {
        tab.recoverSharedConnection()
      }
    }
  }

  func start() {
    workspaceRecovery = WorkspaceRecoveryHint(storage).pending
    wakeObserver = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
      .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.connectionChanged(.wake) }
    if SharedCodexHost.enabled && pathObserver == nil {
      let monitor = NWPathMonitor()
      monitor.pathUpdateHandler = { [weak self] path in
        MainActor.assumeIsolated { self?.connectionChanged(.path(available: path.status == .satisfied)) }
      }
      pathObserver = AnyCancellable { monitor.cancel() }
      monitor.start(queue: .main)
    }
    meter.start()
    restore()
    // The sidebar owns the single read-only index and hover connection.
  }
}

#endif

struct ProjectFolders: Sendable {
  private(set) var paths = [String]()
  private(set) var rejected = 0

  static func available(_ path: String) -> Bool {
    var directory: ObjCBool = false
    return path.hasPrefix("/") && !path.utf8.contains(0)
      && FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
  }

  init(_ urls: [URL]) {
    var seen = Set<Data>()
    for url in urls {
      if Task.isCancelled { return }
      let host = url.host?.lowercased() ?? ""
      guard url.isFileURL, host.isEmpty || host == "localhost",
        url.user == nil, url.password == nil, url.port == nil,
        url.query == nil, url.fragment == nil, !url.path(percentEncoded: false).utf8.contains(0)
      else { rejected += 1; continue }
      let path = url.path
      guard seen.insert(Data(path.utf8)).inserted else { continue }
      guard Self.available(path) else { rejected += 1; continue }
      paths.append(path)
    }
  }
}

// A filesystem lookup on a disconnected volume may wait for a long
// time. Its result belongs to one user action, never a later selection.
@MainActor final class ProjectFolderCheck {
  private var request: (id: UUID, path: String, completion: @MainActor (Bool) -> Void)?
  private let report: @MainActor (String?) -> Void
  private var showing = false
  init(report: @escaping @MainActor (String?) -> Void = { _ in }) { self.report = report }
  var pending: Bool { request != nil }
  func cancel() {
    request = nil
    if showing {
      showing = false
      report(nil)
    }
  }

  func start(_ path: String, verify: @escaping @Sendable (String) -> Bool = ProjectFolders.available,
    completion: @escaping @MainActor (Bool) -> Void) {
    if let current = request, SourceText.identical(current.path, path) {
      request?.completion = completion
      return
    }
    cancel()
    let id = UUID()
    request = (id, path, completion)
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(400)) { [weak self] in
      guard let self, self.request?.id == id else { return }
      self.showing = true
      self.report(path)
    }
    // A blocking stat must not occupy Swift's cooperative thread pool.
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = verify(path)
      DispatchQueue.main.async { [weak self] in
        guard let self, let current = self.request, current.id == id else { return }
        self.cancel()
        current.completion(result)
      }
    }
  }
}

// A conflicting workspace can be backed up during the last synchronous
// save on quit. Keep only its random identifier until the user dismisses
// the notice. Resolve it inside the workspace, never as an arbitrary path.
struct WorkspaceRecoveryHint {
  private let workspace: URL
  private let defaults: UserDefaults
  private let key = "Tandem.workspaceRecoveryID"

  init(_ workspace: URL, defaults: UserDefaults = .standard) {
    self.workspace = workspace
    self.defaults = defaults
  }
  private func file(_ id: UUID) -> URL {
    workspace.deletingPathExtension().appendingPathExtension("recovery-\(id.uuidString).plist")
  }
  private var remembered: URL? {
    guard let token = defaults.string(forKey: key), let id = UUID(uuidString: token) else { return nil }
    return file(id)
  }
  var pending: URL? {
    guard let url = remembered else { return nil }
    var info = stat()
    guard lstat(url.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
    else { return nil }
    return url
  }
  func update(from old: URL?, to next: URL?) {
    if let next {
      let tag = next.deletingPathExtension().pathExtension
      guard let id = UUID(uuidString: String(tag.dropFirst("recovery-".count))),
        next == file(id), next != remembered else { return }
      defaults.set(id.uuidString, forKey: key)
    } else if let old, old == remembered {
      // Another instance may have published a newer backup in the meantime.
      defaults.removeObject(forKey: key)
    }
  }
}

// Bookmarks are independent of the open-tab list. A Codex conversation can
// leave the workspace and be reopened later from the sidebar. Keep only
// stable IDs and numeric coordinates. Never serialize message or preview text.
@MainActor final class ReadingStore {
  struct Line: Codable, Equatable {
    let section: Int, line: Int, character: Int, length: Int
    let inset: Double

    var valid: Bool {
      section >= 0 && line >= 0 && character >= 0 && character < length
        && inset.isFinite && (0...512).contains(inset)
    }
    var record: [String: Any] {
      ["section": section, "line": line, "character": character, "length": length, "inset": inset]
    }
  }
  struct Position: Codable {
    let row: String
    let offset: Double
    var touched = Date()
    var line: Line?
    // A return to the latest message has no readable row. Keep its time
    // for the next merge, in a form older readers already ignore.
    var removed: Bool { row.isEmpty && offset == 0 }
    var valid: Bool {
      offset.isFinite && (-512...10_000_000).contains(offset)
        && row.utf8.count <= 1024
        && (row.utf8.starts(with: "a/".utf8) || row.utf8.starts(with: "m/".utf8)
          || row.utf8.starts(with: "generated/".utf8) || row.utf8.starts(with: "ui/".utf8))
    }
  }
  let file: URL
  private var entries = [String: Position]()
  // Resolve the last scroll in a burst once, before saving or detaching
  // the feed. Providers hold a weak view and never enter the plist.
  typealias Capture = @MainActor (Position) -> Line?
  private var pendingLines = [String: Capture]()
  // A user may scroll within a pending prompt while the server assigns
  // its ID. Keep this intent separate from the durable bookmark file.
  private var provisional = [String: Position]()
  private var loaded = false
  private var dirty = [String: Date]()
  private var retried = false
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

  private func disk(includingRemovals: Bool = false) throws -> [String: Position] {
    guard let size = try fileSize(), size <= 2_000_000 else { return [:] }
    let bytes = try Data(contentsOf: file)
    guard let saved = try? PropertyListDecoder().decode([String: Position].self, from: bytes),
      saved.count <= Self.limit else { return [:] }
    return saved.filter {
      !$0.key.isEmpty && $0.key.utf8.count <= 512 &&
        ($0.value.valid || (includingRemovals && $0.value.removed))
    }
  }

  private func load() {
    guard !loaded else { return }
    loaded = true
    entries = (try? disk()) ?? [:]
  }

  private struct Busy: Error {}
  private static let stampSize = MemoryLayout<TimeInterval>.size

  // Serialize only the disk update. The lock stores a clear time, never a
  // session ID. Even a reset before the first write invalidates older edits.
  private func locked(_ update: (Int32, Date) throws -> Void) throws {
    let folder = file.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let path = folder.appendingPathComponent(".\(file.lastPathComponent).lock")
    let fd = open(path.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
    guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
      info.st_nlink == 1, info.st_size == 0 || info.st_size == Self.stampSize
    else { throw CocoaError(.fileWriteUnknown) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
      if errno == EWOULDBLOCK { throw Busy() }
      throw CocoaError(.fileWriteUnknown)
    }
    var stamp = Date.distantPast.timeIntervalSinceReferenceDate
    let count = pread(fd, &stamp, Self.stampSize, 0)
    guard count == 0 || (count == Self.stampSize && stamp.isFinite) else {
      throw CocoaError(.fileReadUnknown)
    }
    try update(fd, Date(timeIntervalSinceReferenceDate: stamp))
  }

  func position(_ key: String, includingProvisional: Bool = false) -> Position? {
    guard enabled, !key.isEmpty else { return nil }
    load()
    if includingProvisional, let local = provisional[key] { return local }
    return entries[key]
  }

  func resolveLine(_ key: String) {
    guard let capture = pendingLines.removeValue(forKey: key), let mark = entries[key],
      let line = capture(mark), line.valid else { return }
    entries[key]?.line = line
  }

  func set(_ mark: Position?, for key: String, provisional isLocal: Bool = false,
    capture: Capture? = nil) {
    guard enabled, !key.isEmpty, key.utf8.count <= 512, mark?.valid != false else { return }
    load()
    if isLocal {
      provisional[key] = mark
      if provisional.count > Self.limit, let oldest = provisional.min(by: { $0.value.touched < $1.value.touched }) {
        provisional[oldest.key] = nil
      }
    } else if !provisional.isEmpty { provisional[key] = nil }
    let position = isLocal ? nil : mark
    let old = entries[key]
    // A deferred capture doesn't replace a resolved glyph at the same
    // position. Remounting alone must not supersede a peer's newer read.
    guard old?.offset != position?.offset || (capture == nil && old?.line != position?.line)
      || !(old?.row ?? "").utf8.elementsEqual((position?.row ?? "").utf8) else { return }
    entries[key] = position
    if capture != nil || !pendingLines.isEmpty { pendingLines[key] = position == nil ? nil : capture }
    dirty[key] = Date()
    if entries.count > Self.limit, let oldest = entries.min(by: { $0.value.touched < $1.value.touched }) {
      entries[oldest.key] = nil
      pendingLines[oldest.key] = nil
      dirty[oldest.key] = nil
    }
    retried = false
    schedule(after: .milliseconds(700))
  }

  private func schedule(after delay: Duration) {
    deadline = .now.advanced(by: delay)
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
    guard !dirty.isEmpty, enabled else { return }
    writer?.cancel()
    writer = nil
    for key in pendingLines.keys { resolveLine(key) }
    do {
      try locked { _, cleared in
        // Merge per conversation. A stale process must not undo a reset
        // or replace a more recent position saved by another instance.
        var merged = try disk(includingRemovals: true)
        let now = Date()
        var changed = false
        // Ignore dates from a clock that was subsequently set back.
        for (key, time) in dirty where time > cleared || cleared > now {
          if let saved = merged[key], saved.touched > time && saved.touched <= now { continue }
          // A peer may still have an older scroll pending, even if neither
          // instance has checkpointed the first bookmark yet.
          merged[key] = entries[key] ?? Position(row: "", offset: 0, touched: time)
          changed = true
        }
        if changed {
          if merged.count > Self.limit {
            // Preserve the legacy file limit without displacing live bookmarks.
            let oldest = merged.sorted {
              if $0.value.removed != $1.value.removed { return $0.value.removed }
              return $0.value.touched < $1.value.touched
            }.dropLast(Self.limit)
            for (key, _) in oldest { merged[key] = nil }
          }
          // PropertyListEncoder can coalesce canonically equal row strings.
          let records = merged.mapValues {
            var fields: [String: Any] = ["row": $0.row, "offset": $0.offset, "touched": $0.touched]
            fields["line"] = $0.line?.record
            return fields
          }
          let bytes = try PropertyListSerialization.data(fromPropertyList: records, format: .binary, options: 0)
          try bytes.write(to: file, options: .atomic)
          try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        entries = merged.filter { !$0.value.removed }
        dirty.removeAll()
      }
    } catch is Busy where !retried {
      retried = true
      schedule(after: .milliseconds(80))
    } catch {
      // A transient cache failure must never block saving a draft or quitting.
      // Keep the changes for the next workspace save.
    }
  }

  @discardableResult func clear() -> Bool {
    // Never recursively delete a directory. Keep the in-memory positions
    // and pending edits intact if the file cannot be removed.
    do {
      try locked { fd, previous in
        let exists = try fileSize() != nil
        var stamp = Date().timeIntervalSinceReferenceDate
        guard pwrite(fd, &stamp, Self.stampSize, 0) == Self.stampSize else {
          throw CocoaError(.fileWriteUnknown)
        }
        if exists, unlink(file.path) != 0, errno != ENOENT {
          stamp = previous.timeIntervalSinceReferenceDate
          _ = pwrite(fd, &stamp, Self.stampSize, 0)
          throw CocoaError(.fileWriteNoPermission)
        }
      }
    } catch { return false }
    writer?.cancel()
    writer = nil
    loaded = true
    entries.removeAll()
    pendingLines.removeAll()
    provisional.removeAll()
    dirty.removeAll()
    return true
  }
}

// A missing or malformed optional glyph hint must not invalidate the
// original row offset or the other conversations in a legacy file.
extension ReadingStore.Position {
  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    row = try fields.decode(String.self, forKey: .row)
    offset = try fields.decode(Double.self, forKey: .offset)
    touched = try fields.decode(Date.self, forKey: .touched)
    if offset > 0, row.hasPrefix("a/"),
      let hint = try? fields.decode(ReadingStore.Line.self, forKey: .line), hint.valid {
      line = hint
    }
  }
}
