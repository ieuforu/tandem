import SwiftUI

@main struct UsageTest {
  @MainActor static func main() async throws {
    _ = NSApplication.shared
    let root = URL(fileURLWithPath: CommandLine.arguments[1])
    let dir = root.appendingPathComponent("sessions")
    let archive = root.appendingPathComponent("archived_sessions")
    for d in [dir, archive] {
      try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    }
    let log = dir.appendingPathComponent("test.jsonl")
    let today = Calendar.current.startOfDay(for: Date())
    let time = ISO8601DateFormatter()
    func entry(_ n: Int) throws -> Data {
      let usage: JSON = ["input_tokens": n * 10, "output_tokens": n, "cached_input_tokens": n * 6]
      let data: JSON = [
        "timestamp": time.string(from: today),
        "payload": ["type": "token_count", "info": ["total_token_usage": usage]] as JSON,
      ]
      return try JSONSerialization.data(withJSONObject: data) + Data([10])
    }
    func append(_ data: Data) throws {
      let file = try FileHandle(forWritingTo: log)
      defer { try? file.close() }
      try file.seekToEnd()
      try file.write(contentsOf: data)
    }
    try entry(1).write(to: log)
    let index = WeekIndex()
    var week = await index.read(root: root)
    precondition(week.total == 11)
    let total = await index.bytesRead
    _ = await index.read(root: root)
    let repeatBytes = await index.bytesRead
    precondition(total == repeatBytes)
    let second = try entry(2)
    try append(second.dropLast())
    week = await index.read(root: root)
    precondition(week.total == 11)
    try append(Data([10]))
    week = await index.read(root: root)
    precondition(week.total == 22 && week.cached == 12)
    let archiveLog = archive.appendingPathComponent("test.jsonl")
    try FileManager.default.copyItem(at: log, to: archiveLog)
    week = await index.read(root: root)
    precondition(week.total == 22)
    try FileManager.default.removeItem(at: archiveLog)
    week = await index.read(
      root: root, now: Calendar.current.date(byAdding: .day, value: 7, to: today)!)
    precondition(week.total == 0)
    print("PASS incremental read, partial writes, duplicate archives and rollover")
    @MainActor final class Fixture {
      var calls = 0, fail = false
      var hold = false
      var resume: CheckedContinuation<Void, Never>?
      let reset = Int(Date().timeIntervalSince1970) + 60 * 60 * 48
      func reply() async throws -> JSON {
        calls += 1
        if hold { await withCheckedContinuation { resume = $0 } }
        try await Task.sleep(for: .milliseconds(100))
        if fail { throw Issue("offline") }
        return [
          "rateLimits": [
            "primary": ["windowDurationMins": 300, "usedPercent": 13 + calls, "resetsAt": reset],
            "secondary": ["windowDurationMins": 10080, "usedPercent": 7, "resetsAt": reset],
            "limitId": "codex",
          ] as JSON
        ]
      }
    }
    let f = Fixture()
    let m = Meter(root: root, snapshot: { try await f.reply() })
    m.start()
    m.start()
    try await Task.sleep(for: .milliseconds(550))
    precondition(f.calls == 1 && m.limits.count == 2 && m.week?.total == 22)
    let c = Chat(.codex, nil, root.path)
    c.meter = m
    func push(_ n: Int) {
      c.event(
        "account/rateLimits/updated", ["rateLimits": ["secondary": ["usedPercent": n]] as JSON], nil
      )
    }
    push(8)
    precondition(
      m.limits.last?.used == 8
        && m.limits.last?.reset == Date(timeIntervalSince1970: Double(f.reset)))
    c.event(
      "account/rateLimits/updated",
      [
        "rateLimits": [
          "limitId": "other", "primary": ["usedPercent": 97, "windowDurationMins": 10080],
        ] as JSON
      ], nil)
    precondition(m.limits.last?.used == 8)
    let refreshing = Task { await m.refresh() }
    try await Task.sleep(for: .milliseconds(30))
    push(9)
    await refreshing.value
    precondition(m.limits.last?.used == 9 && m.limits.first?.used == 15)
    f.fail = true
    await m.refresh()
    precondition(m.unavailable && m.limits.last?.used == 9)
    push(10)
    precondition(!m.unavailable)
    print(
      "PASS startup deduplication, sparse push, matching limit IDs, delayed snapshots and offline fallback"
    )
    try append(entry(3))
    for _ in 0..<80 where m.week?.total != 33 { try await Task.sleep(for: .milliseconds(100)) }
    guard m.week?.total == 33 else {
      print("FAIL log watch", m.week?.total ?? -1)
      exit(3)
    }
    precondition(f.calls == 3)
    print("PASS FSEvents append without opening panel or fetching account")
    let reads = f.calls
    for i in 0..<3 {
      let host = NSHostingView(
        rootView: WeekPanel(meter: m).background(Color.white).environment(\.colorScheme, .light)
          .lineLimit(1))
      let w = NSWindow(
        contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: .borderless,
        backing: .buffered, defer: false)
      w.contentView = host
      w.alphaValue = 0
      w.orderFront(nil)
      try await Task.sleep(for: .milliseconds(180))
      if i == 2 {
        push(11)
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])!.write(
          to: root.appendingPathComponent("panel.png"))
      }
      w.orderOut(nil)
    }
    precondition(f.calls == reads)
    print("PASS 3 panel mounts, 0 extra requests")
    f.fail = false
    m.reconcile(now: Date().addingTimeInterval(300))
    try await Task.sleep(for: .milliseconds(180))
    precondition(f.calls == reads)
    m.reconcile(now: Date().addingTimeInterval(910))
    try await Task.sleep(for: .milliseconds(250))
    precondition(f.calls == reads + 1)
    c.event("account/updated", ["authMode": "chatgpt"], nil)
    precondition(m.limits.isEmpty && m.updated == nil)
    try await Task.sleep(for: .milliseconds(250))
    precondition(f.calls == reads + 2 && m.limits.count == 2)
    print("PASS fallback and account change")

    let beforePause = f.calls
    m.receive("turn/completed", [:])  // Debounce already in flight.
    m.setSuspended(true)
    m.setSuspended(true)
    push(17)
    precondition(m.limits.last?.used == 17)
    c.event("account/updated", ["authMode": "chatgpt"], nil)
    precondition(m.limits.isEmpty && m.updated == nil)
    try append(entry(4))
    let logRevision = m.logRevision
    for _ in 0..<50 { m.receive("thread/tokenUsage/updated", [:]) }
    precondition(m.logRevision == logRevision + 50)
    m.reconcile(now: Date().addingTimeInterval(910))
    try await Task.sleep(for: .milliseconds(1600))
    precondition(f.calls == beforePause && m.week?.total == 33)
    m.setSuspended(false)
    m.setSuspended(false)
    for _ in 0..<80 where m.week?.total != 44 || m.limits.count != 2 {
      try await Task.sleep(for: .milliseconds(100))
    }
    precondition(f.calls == beforePause + 1 && m.week?.total == 44 && m.limits.count == 2)
    print("PASS hidden workspace accepts pushes, defers log reads and refreshes the new account once")

    // Simulate an external login while the previous snapshot is in flight.
    let beforeLogin = f.calls
    f.hold = true
    let stale = Task { await m.refresh() }
    for _ in 0..<100 where f.resume == nil { try await Task.sleep(for: .milliseconds(10)) }
    guard let resume = f.resume else { throw Issue("missing held snapshot") }
    f.resume = nil
    f.hold = false
    m.setSuspended(true)
    m.invalidateAccount()
    resume.resume()
    await stale.value
    precondition(f.calls == beforeLogin + 1 && m.limits.isEmpty && m.updated == nil)
    m.setSuspended(false)
    m.reconcile()
    m.reconcile()
    for _ in 0..<100 where m.limits.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    precondition(f.calls == beforeLogin + 2 && m.limits.first?.used == 13 + f.calls)
    print("PASS late snapshot from the old login ignored and repeated wake events coalesced")
  }
}
