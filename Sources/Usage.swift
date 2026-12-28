import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
#if !USAGE_LOG_TEST
import AppKit
import Combine
import CoreServices
#endif

// Server dates are calendar labels. Never shift them by a time-zone offset.
struct AccountMonth {
  struct Day: Identifiable {
    let id: String
    let tokens: Int?
    var label: String { String(id.suffix(5)).replacingOccurrences(of: "-", with: "/") }
  }
  let days: [Day]
  let total: Int
  var reported: Int { days.compactMap(\.tokens).count }

  init?(_ reply: JSON, now: Date = Date(), zone: TimeZone = .current) {
    guard let rows = reply["dailyUsageBuckets"] as? [JSON] else { return nil }
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = zone
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = cal
    formatter.timeZone = zone
    formatter.dateFormat = "yyyy-MM-dd"
    let keys = (-29...0).map { formatter.string(from: cal.date(byAdding: .day, value: $0, to: now)!) }
    var values = [String: Int]()
    var sum = 0
    for row in rows {
      let key = row.str("startDate")
      guard keys.contains(key) else { continue }
      guard let n = WireJSON.integerID(row["tokens"]), n >= 0 else { return nil }
      if let previous = values[key] {
        guard previous == n else { return nil }
        continue
      }
      guard sum <= Int.max - n else { return nil }
      values[key] = n
      sum += n
    }
    days = keys.map { Day(id: $0, tokens: values[$0]) }
    total = sum
  }
}

// The seven-day chart includes all local clients and archived sessions.
// Keep only usage deltas and byte offsets. Never persist message content.
actor WeekIndex {
  enum SampleKey: Hashable, Sendable {
    case turn(UUID, Int, Int, Int)
    case event(String, String, Int, Int, Int)
  }
  struct Sample: Sendable {
    var date: Date, input: Int, output: Int, cached: Int
  }
  struct Log: Sendable {
    var inode: UInt64 = 0
    var offset: Int64 = 0
    var skippingLongLine = false
    var size: Int64 = 0
    var modified: Date?
    var changed = (0, 0)
    var boundary: Int?
    var previous = (0, 0, 0)
    var session: String?
    var forkedFrom: String?
    var forkTime: Int?
    var replaying = false
    var turn: UUID?
    var samples: [(key: SampleKey, value: Sample)] = []
  }
  private var logs = [URL: Log]()
  // Count bytes parsed and bytes used to check an append separately.
  private(set) var bytesRead = 0
  private(set) var verificationBytes = 0
  private static func changeTime(_ info: stat) -> (Int, Int) {
    #if canImport(Darwin)
      (Int(info.st_ctimespec.tv_sec), Int(info.st_ctimespec.tv_nsec))
    #else
      (Int(info.st_ctim.tv_sec), Int(info.st_ctim.tv_nsec))
    #endif
  }
  // A longer file can also be an in-place rewrite. Sample the previous
  // end before resuming. Only a process-local hash survives the read.
  private static let probeSize = 128
  private static func digest(_ bytes: UnsafeRawBufferPointer) -> Int {
    var hash = Hasher()
    hash.combine(bytes: bytes)
    return hash.finalize()
  }
  private func boundary(_ fd: Int32, at end: Int64) -> Int? {
    let n = min(Int(end), Self.probeSize)
    return withUnsafeTemporaryAllocation(byteCount: n, alignment: 1) { bytes in
      guard let address = bytes.baseAddress else { return nil }
      let count = pread(fd, address, n, off_t(end) - off_t(n))
      verificationBytes += max(0, count)
      guard count == n else { return nil }
      return Self.digest(UnsafeRawBufferPointer(bytes))
    }
  }
  private let precise: ISO8601DateFormatter = {
    let parser = ISO8601DateFormatter()
    parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return parser
  }()
  private let standard = ISO8601DateFormatter()
  // A fork can replay several ancestors with fresh timestamps. Keep
  // counters from that prefix but never assign its usage to the fork day.
  private func usageInfo(_ row: JSON, log: inout Log) -> JSON? {
    let payload = row.obj("payload")
    if row.str("type") == "session_meta" {
      let id = payload.str("id")
      guard !id.isEmpty else { return nil }
      if log.session == nil {
        log.session = id
        let parent = payload.str("forked_from_id")
        guard !parent.isEmpty, parent != id else { return nil }
        let ts = payload.str("timestamp")
        if let date = precise.date(from: ts) ?? standard.date(from: ts) {
          log.forkTime = Int(date.timeIntervalSince1970)
        }
        // From Codex 0.152 the settings after a fork identify their owner.
        // An older log can first acquire that event on a later resume.
        let version = payload.str("cli_version").split(separator: ".", maxSplits: 2)
        if version.count == 3, let major = Int(version[0]), let minor = Int(version[1]),
          (major, minor) >= (0, 152) {
          log.forkedFrom = parent
        }
      } else if log.forkedFrom == id, log.samples.isEmpty {
        log.replaying = true
      }
      return nil
    }
    switch payload.str("type") {
    case "task_started":
      log.turn = UUID(uuidString: payload.str("turn_id"))
      if let created = log.forkTime {
        // An inherited turn may already be outside the seven-day scan.
        // A newer turn also recovers from a missing settings record.
        let started = payload["started_at"] as? Int
        if let started, started > created { log.forkedFrom = nil }
        if log.forkedFrom == nil { log.replaying = started.map { $0 < created } ?? false }
      }
    case "thread_settings_applied" where log.forkedFrom != nil && payload.str("thread_id") == log.session:
      log.forkedFrom = nil
      log.forkTime = nil
      log.replaying = false
      log.turn = nil
    case "token_count": return payload.obj("info")
    default: break
    }
    return nil
  }
  private var since: Date?
  // A token_count row is typically under 2 KiB. Attachments and command
  // output can occupy tens of MiB on a single, still-growing JSONL line.
  private static let recordLimit = 1 << 20
  private func scan(_ url: URL, modified: Date?, size: Int64, start: Date) -> Log? {
    guard let file = fopen(url.path, "r") else { return nil }
    defer { fclose(file) }
    var statInfo = stat()
    let fd = fileno(file)
    guard fstat(fd, &statInfo) == 0 else { return nil }
    var log = logs[url] ?? Log()
    if log.inode != statInfo.st_ino || size <= log.size
      || (log.size > 0 && (log.boundary == nil || boundary(fd, at: log.size) != log.boundary))
    {
      log = Log(inode: UInt64(statInfo.st_ino))
    }
    guard fseeko(file, off_t(log.offset), SEEK_SET) == 0 else { return nil }
    let capacity = min(Self.recordLimit, Int(size - log.offset))
    let ptr = UnsafeMutablePointer<CChar>.allocate(capacity: capacity + 1)
    defer { ptr.deallocate() }
    while log.offset < size {
      // Stop at the observed EOF even if the CLI appends during this scan.
      let limit = min(Self.recordLimit, Int(size - log.offset))
      guard fgets(ptr, Int32(limit + 1), file) != nil else { return nil }
      // Use the byte position instead of strlen, even for a malformed
      // line with a NUL byte. Never resume in the middle of such a row.
      let end = Int64(ftello(file))
      guard end > log.offset, end - log.offset <= limit else { return nil }
      let count = Int(end - log.offset)
      bytesRead += count
      if end == size {
        let n = min(Int(size), Self.probeSize)
        log.boundary = count < n ? boundary(fd, at: size)
          : Self.digest(UnsafeRawBufferPointer(start: ptr + (count - n), count: n))
      }
      let complete = ptr[count - 1] == 10
      // Keep the start offset of a normal partial row. For an oversized
      // row, only remember to skip through its newline on the next append.
      if !complete && !log.skippingLongLine && count < Self.recordLimit { break }
      let skipping = log.skippingLongLine
      log.skippingLongLine = !complete
      log.offset = end
      guard complete && !skipping else { continue }
      #if !canImport(Darwin)
        let bytes = Data(bytesNoCopy: ptr, count: count, deallocator: .none)
      #endif
      func contains(_ tag: String) -> Bool {
        #if canImport(Darwin)
          strnstr(ptr, tag, count) != nil
        #else
          bytes.range(of: Data(tag.utf8)) != nil
        #endif
      }
      guard contains("\"token_count\"") || contains("\"task_started\"")
        || ((log.session == nil || log.forkedFrom != nil) && contains("\"session_meta\""))
        || (log.forkedFrom != nil && contains("\"thread_settings_applied\""))
      else { continue }
      #if canImport(Darwin)
        let bytes = Data(bytesNoCopy: ptr, count: count, deallocator: .none)
      #endif
      guard let j = try? JSONSerialization.jsonObject(with: bytes) as? JSON,
        let info = usageInfo(j, log: &log)
      else { continue }
      let ts = j.str("timestamp")
      let t = info.obj("total_token_usage")
      guard let a = t["input_tokens"] as? Int, let b = t["output_tokens"] as? Int,
        a >= 0, b >= 0, a <= Int.max - b
      else { continue }
      let c = max(0, t["cached_input_tokens"] as? Int ?? 0)
      let old = log.previous
      // Keep the inherited baseline so the first new row adds only its delta.
      log.previous = (a, b, c)
      guard !log.replaying, let date = precise.date(from: ts) ?? standard.date(from: ts), date >= start else {
        continue
      }
      let last = info.obj("last_token_usage")
      let x = max(0, min(a - old.0, last["input_tokens"] as? Int ?? a))
      let y = max(0, min(b - old.1, last["output_tokens"] as? Int ?? b))
      guard x > 0 || y > 0 else { continue }
      let cached = max(0, min(x, c - old.2, last["cached_input_tokens"] as? Int ?? c))
      // Older forks rewrite timestamps too, but retain the turn UUID.
      // For rows without a turn, scope the timestamp to the session.
      let key: SampleKey
      if let turn = log.turn {
        key = .turn(turn, a, b, c)
      } else {
        let source = log.forkedFrom ?? log.session ?? url.lastPathComponent
        key = .event(source, ts, a, b, c)
      }
      log.samples.append((key, Sample(date: date, input: x, output: y, cached: cached)))
    }
    guard ferror(file) == 0 else { return nil }
    log.changed = Self.changeTime(statInfo)
    log.modified = modified
    log.size = size
    return log
  }

  func read(root: URL, now: Date = Date(), calendar cal: Calendar = .current) -> Week {
    // Calculate seven local boundaries once per refresh. Midnight does
    // not exist on every date in all time zones.
    let days = (0..<7).map {
      cal.startOfDay(for: cal.date(byAdding: .day, value: -$0, to: now)!)
    }
    let start = days[6]
    if let since, start != since {
      if start < since {
        logs.removeAll()
      } else {
        // A conversation can stay active for weeks. Keep its accumulated
        // counters for the next delta without retaining expired samples.
        for url in Array(logs.keys) { logs[url]?.samples.removeAll { $0.value.date < start } }
      }
    }
    since = start
    var week = Week()
    for day in days { week.days[day] = 0 }
    var live = Set<URL>()
    let keys: Set<URLResourceKey> = [
      .contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey,
    ]
    for name in ["sessions", "archived_sessions"] {
      let dir = root.appendingPathComponent(name)
      guard FileManager.default.fileExists(atPath: dir.path) else { continue }
      guard
        let it = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: Array(keys))
      else {
        week.skipped += 1
        continue
      }
      for case let url as URL in it where url.pathExtension == "jsonl" {
        guard let attr = try? url.resourceValues(forKeys: keys), attr.isRegularFile == true,
          attr.isSymbolicLink != true,
          (attr.contentModificationDate ?? now) >= start, let size = attr.fileSize
        else { continue }
        live.insert(url)
        let m = attr.contentModificationDate
        if let known = logs[url], known.modified == m && known.size == Int64(size) {
          // Restores can preserve both size and modification date, even
          // when writing back into the same inode.
          var current = stat()
          if lstat(url.path, &current) == 0 && current.st_ino == known.inode,
            Self.changeTime(current) == known.changed { continue }
        }
        if let log = scan(url, modified: m, size: Int64(size), start: start) {
          logs[url] = log
        } else {
          week.skipped += 1
        }
      }
    }
    logs = logs.filter { live.contains($0.key) }
    var seen = [SampleKey: (sample: Sample, session: String)]()
    for (url, log) in logs {
      // Archive copies retain the session ID. Without metadata, moves
      // between sessions/ and archived_sessions/ preserve the filename.
      let session = log.session ?? url.lastPathComponent
      for (key, s) in log.samples where s.date >= start && s.date <= now {
        // A later fork may be enumerated before the original rollout.
        if let prior = seen[key], prior.sample.date <= s.date { continue }
        seen[key] = (s, session)
      }
    }
    for (s, session) in seen.values {
      guard week.total <= Int.max - s.input - s.output,
        let day = days.first(where: { $0 <= s.date }) else { continue }
      week.input += s.input
      week.output += s.output
      week.cached += s.cached
      week.days[day, default: 0] += s.input + s.output
      week.sessions.insert(session)
    }
    return week
  }
}

#if !USAGE_LOG_TEST
// FSEvents also sees writes from the official CLI, including moves into archive.
private final class LogWatch {
  private var stream: FSEventStreamRef?
  private final class Handler: Sendable {
    let changed: @MainActor @Sendable () -> Void
    init(_ fn: @escaping @MainActor @Sendable () -> Void) { changed = fn }
  }
  init(root: URL, changed: @escaping @MainActor @Sendable () -> Void) {
    let handler = Handler(changed)
    var ctx = FSEventStreamContext(
      version: 0, info: Unmanaged.passUnretained(handler).toOpaque(),
      retain: {
        guard let ptr = $0 else { return nil }
        _ = Unmanaged<Handler>.fromOpaque(ptr).retain()
        return ptr
      }, release: { if let ptr = $0 { Unmanaged<Handler>.fromOpaque(ptr).release() } },
      copyDescription: nil)
    let paths = ["sessions", "archived_sessions"].map { root.appendingPathComponent($0).path }
    stream = withExtendedLifetime(handler) {
      FSEventStreamCreate(
        nil,
        { _, info, _, _, _, _ in
          guard let info else { return }
          let handler = Unmanaged<Handler>.fromOpaque(info).takeUnretainedValue()
          MainActor.assumeIsolated { handler.changed() }
        }, &ctx, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.5,
        FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents))
    }
    if let stream {
      FSEventStreamSetDispatchQueue(stream, .main)
      if !FSEventStreamStart(stream) {
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
      }
    }
  }
  deinit {
    if let stream {
      FSEventStreamStop(stream)
      FSEventStreamInvalidate(stream)
      FSEventStreamRelease(stream)
    }
  }
}

@MainActor final class Meter: ObservableObject {
  @Published var limits = [WindowLimit]()
  @Published var week: Week?
  @Published private(set) var usageRevision = 0
  @Published private(set) var month: AccountMonth?
  @Published private(set) var monthFailed = false
  @Published private(set) var monthLoading = false

  func readMonth() async {
    guard !monthLoading else { return }
    let revision = usageRevision
    monthLoading = true
    monthFailed = false
    defer { if revision == usageRevision { monthLoading = false } }
    do {
      let reply = try await readBuckets()
      guard revision == usageRevision else { return }
      month = AccountMonth(reply)
      monthFailed = month == nil
    } catch {
      if revision == usageRevision { month = nil; monthFailed = true }
    }
  }

  @Published var loading = false
  @Published var updated: Date?
  @Published var localUpdated: Date?
  @Published var unavailable = false
  private let root: URL
  private let readSnapshot: @MainActor () async throws -> JSON
  private let readBuckets: @MainActor () async throws -> JSON
  private let index = WeekIndex()
  private var bucket = "codex"
  private var readingLocal = false
  private var dirty = false
  // A resume can refresh the sidebar before the debounced log scan
  // finishes. Count real input events, independent of scan scheduling.
  private(set) var logRevision: UInt64 = 0
  private var lastRead: Date?
  private var lastWeekly: Date?
  // Either quota slot can change duration. Keep its identity across
  // sparse pushes and retain newer pushes over an in-flight snapshot.
  private typealias Slots = [String: WindowLimit]
  private var slots = Slots()
  private var changedSlots = Set<String>()
  private var awaitingDuration = [String: (used: Int, reset: Date?)]()
  // Initializing another CLI can emit account/updated for the same login.
  // Only an observed login change should retire existing chat connections.
  private(set) var account = 0
  let accountInvalidated = PassthroughSubject<Void, Never>()
  private var snapshotVersion = 0
  private var confirmingLogin = false
  private var needsRead = false
  private var accountQueued = false
  private var suspended = false
  private var watch: LogWatch?
  private var changes = Set<AnyCancellable>()
  private var pending: Task<Void, Never>?
  private var timer: Task<Void, Never>?
  init(root: URL? = nil, snapshot: (@MainActor () async throws -> JSON)? = nil,
    buckets: (@MainActor () async throws -> JSON)? = nil
  ) {
    readBuckets = buckets ?? {
      let rpc = RPC()
      defer { rpc.close() }
      try await rpc.connect(.codex, cwd: NSHomeDirectory())
      return try await rpc.call("account/usage/read", [:], timeout: 15)
    }
    self.root =
      root ?? ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
      ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    readSnapshot =
      snapshot ?? {
        let rpc = RPC()
        defer { rpc.close() }
        try await rpc.connect(.codex, cwd: NSHomeDirectory())
        return try await rpc.call("account/rateLimits/read", [:], timeout: 12)
      }
  }

  func start() {
    guard watch == nil else { return }
    watch = LogWatch(root: root) { [weak self] in self?.logChanged() }
    NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
      .merge(
        with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
      )
      .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.reconcile() }.store(
        in: &changes)
    guard !suspended else { return }
    startTimer()
    Task { if !suspended { await refresh() } }
  }
  func setSuspended(_ value: Bool) {
    guard value != suspended else { return }
    suspended = value
    if value {
      timer?.cancel()
      timer = nil
      // Leave FSEvents subscribed. A burst of writes, including one
      // already waiting for debounce, only sets one bit while hidden.
      if pending != nil {
        pending?.cancel()
        pending = nil
        dirty = true
      }
    } else if watch != nil {
      startTimer()
      reconcile()
    }
  }
  private func startTimer() {
    timer = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(60)) } catch { return }
        guard let self else { return }
        self.reconcile()
      }
    }
  }
  private func needsNewDay(at now: Date) -> Bool {
    week?.days.keys.max() != Calendar.current.startOfDay(for: now)
  }
  func reconcile(now: Date = Date()) {
    guard !suspended else { return }
    if dirty || now.timeIntervalSince(localUpdated ?? .distantPast) > 900
      || needsNewDay(at: now)
    {
      scheduleLocal()
    }
    // A short-window push can't confirm whether this account has a weekly
    // limit. Retry until that window or a full snapshot arrives.
    let age = now.timeIntervalSince(lastWeekly ?? .distantPast)
    let expired = limits.contains { ($0.reset ?? .distantFuture) <= now }
    let due = age >= 900 || unavailable || expired
    if needsRead || (due && now.timeIntervalSince(lastRead ?? .distantPast) >= 120) {
      scheduleAccount()
    }
  }
  func receive(_ method: String, _ p: JSON) {
    switch method {
    case "account/rateLimits/updated":
      guard !confirmingLogin else { return }
      let data = p.obj("rateLimits")
      guard data.str("limitId").isEmpty || data.str("limitId") == bucket else { return }
      let windows = decode(data, durations: slots.mapValues(\.minutes))
      if loading {
        // The first push may arrive before we know which window this slot
        // represents. Keep only its latest valid counters for this request.
        for key in ["primary", "secondary"] where slots[key] == nil {
          let value = data.obj(key)
          guard value["windowDurationMins"] == nil || value["windowDurationMins"] is NSNull,
            let used = value["usedPercent"] as? Int, (0...100).contains(used) else { continue }
          let reset = (value["resetsAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
          awaitingDuration[key] = (used, reset)
        }
        changedSlots.formUnion(windows.keys)
      }
      guard !windows.isEmpty else { return }
      merge(windows, into: slots)
      if windows.values.contains(where: { $0.minutes == 10080 }) { lastWeekly = Date() }
      updated = Date()
      if lastWeekly != nil { unavailable = false }
    case "account/updated":
      guard p.str("reason") != "workspaceRoutingReady" else { return }
      // An unscoped notification alone cannot identify the new owner.
      // A previous CLI can still push values during the very first read.
      confirmingLogin = true
      resetSnapshot()
    case "thread/tokenUsage/updated", "turn/completed": logChanged()
    default: break
    }
  }
  func invalidateAccount() {
    account &+= 1
    accountInvalidated.send()
    confirmingLogin = false
    resetSnapshot()
  }
  private func resetSnapshot() {
    usageRevision &+= 1
    month = nil
    monthLoading = false
    monthFailed = false
    snapshotVersion &+= 1
    limits = []
    bucket = "codex"
    slots.removeAll()
    changedSlots.removeAll()
    awaitingDuration.removeAll()
    updated = nil
    lastWeekly = nil
    unavailable = false
    needsRead = true
    scheduleAccount()
  }
  private func scheduleAccount() {
    guard watch != nil, !suspended, !loading, !accountQueued else { return }
    accountQueued = true
    Task { [weak self] in
      guard let self, self.accountQueued else { return }
      self.accountQueued = false
      await self.readAccount()
    }
  }
  private func decode(_ data: JSON, durations: [String: Int] = [:]) -> Slots {
    var result = Slots()
    for key in ["primary", "secondary"] {
      guard let slot = data[key] as? JSON,
        let value = WindowLimit.read([key: slot], durations: durations).first,
        !result.values.contains(where: { $0.minutes == value.minutes }) else { continue }
      result[key] = value
    }
    return result
  }
  private func merge(_ incoming: Slots, into base: Slots) {
    var combined = base
    for (key, var value) in incoming {
      // A weekly limit can move between slots. Avoid duplicate row IDs
      // and never reuse a five-hour reset for a differently sized window.
      if value.reset == nil {
        value.reset = base.values.first { $0.minutes == value.minutes }?.reset
      }
      combined = combined.filter { $0.value.minutes != value.minutes }
      combined[key] = value
    }
    slots = combined
    limits = combined.values.sorted { $0.minutes < $1.minutes }
  }
  private func readAccount(explicit: Bool = false) async {
    guard !loading, explicit || !suspended else { return }
    accountQueued = false
    needsRead = false
    loading = true
    defer {
      awaitingDuration.removeAll()
      loading = false
      if needsRead { scheduleAccount() }
    }
    lastRead = Date()
    changedSlots.removeAll()
    let version = snapshotVersion
    do {
      let reply = try await readSnapshot()
      guard snapshotVersion == version else { return }
      let data = reply.obj("rateLimitsByLimitId")["codex"] as? JSON ?? reply.obj("rateLimits")
      guard !data.isEmpty else { throw Issue("额度暂不可用") }
      var windows = decode(data)
      if windows.isEmpty && ["primary", "secondary"].contains(where: {
        data[$0] != nil && !(data[$0] is NSNull)
      }) { throw Issue("额度窗口数据无效") }
      confirmingLogin = false
      bucket = data.str("limitId").isEmpty ? "codex" : data.str("limitId")
      for (key, push) in awaitingDuration where !changedSlots.contains(key) {
        guard let window = windows[key] else { continue }
        windows[key] = WindowLimit(
          minutes: window.minutes, used: push.used, reset: push.reset ?? window.reset)
      }
      merge(slots.filter { changedSlots.contains($0.key) }, into: windows)
      updated = Date()
      lastWeekly = updated
      unavailable = false
    } catch {
      if snapshotVersion == version && (changedSlots.isEmpty || lastWeekly == nil) { unavailable = true }
    }
  }
  private func logChanged() {
    logRevision &+= 1
    scheduleLocal()
  }
  private func scheduleLocal() {
    if suspended || readingLocal {
      dirty = true
      return
    }
    guard pending == nil else { return }
    pending = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(1200)) } catch { return }
      guard !Task.isCancelled else { return }
      self?.pending = nil
      await self?.readLocal()
    }
  }
  func readLocal(now: Date = Date()) async {
    guard !readingLocal else { return }
    pending?.cancel()
    pending = nil
    dirty = false
    readingLocal = true
    let result = await index.read(root: root, now: now)
    week = result
    // Use the cutoff shown by the chart. A long initial scan can cross
    // local midnight or a time-zone change even with no new file events.
    localUpdated = now
    readingLocal = false
    if dirty || needsNewDay(at: Date()) { scheduleLocal() }
  }
  func refresh() async {
    async let local: Void = readLocal()
    await readAccount(explicit: true)
    await local
  }
  deinit {
    timer?.cancel()
    pending?.cancel()
  }
}
#endif
