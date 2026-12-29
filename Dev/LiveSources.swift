import Darwin
import Foundation

// Keep source reads and byte comparisons off the UI thread. Editors can
// overwrite a file in place or replace its inode with an atomic rename.
actor LiveSources {
  private final class Watch {
    let source: DispatchSourceFileSystemObject

    init?(_ url: URL, notify: @escaping @Sendable () -> Void) {
      let fd = open(url.path, O_EVTONLY | O_CLOEXEC)
      guard fd >= 0 else { return nil }
      source = DispatchSource.makeFileSystemObjectSource(
        fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .revoke],
        queue: .global(qos: .utility))
      source.setEventHandler(handler: notify)
      source.setCancelHandler { close(fd) }
      source.activate()
    }

    deinit { source.cancel() }
  }

  let events: AsyncStream<Void>
  private let signal: AsyncStream<Void>.Continuation
  private let files: [URL]
  private let paths: [URL]
  private var watches: [Watch] = []
  private var pending: Task<Void, Never>?
  private var previous: [Data?]?

  init(_ files: [URL]) {
    self.files = files
    paths = Array(Set(files.map { $0.deletingLastPathComponent() })) + files
    (events, signal) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    signal.yield()
  }

  private func schedule(after delay: Duration = .milliseconds(180)) {
    pending?.cancel()
    pending = Task { [signal] in
      do { try await Task.sleep(for: delay) } catch { return }
      signal.yield()
    }
  }

  private func snapshot() -> [Data?] {
    files.map { try? Data(contentsOf: $0) }
  }

  func changed() -> Bool {
    // Arm the replacement watches before releasing the old descriptors.
    // A directory watch also catches a deleted source being recreated.
    watches = paths.compactMap { path in
      Watch(path) { [weak self] in Task { await self?.schedule() } }
    }
    // Recover if the checkout temporarily disappeared or descriptors ran out.
    if watches.count != paths.count { schedule(after: .seconds(3)) }
    let next = snapshot()
    guard next != previous else { return false }
    previous = next
    return true
  }

  func stillCurrent() -> Bool {
    guard snapshot() != previous else { return true }
    // A save during compilation may already be buffered. Never install the
    // obsolete view, even if the editor immediately reverts the change.
    previous = nil
    schedule()
    return false
  }
}
