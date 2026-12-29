#if USAGE_LOG_TEST
import Foundation
// The offline reader needs the shared RPC dictionary helpers only.
struct HistoryPage {
  var next = ""
  init(_ rows: [JSON]) {}
}
#else
import SwiftUI
#endif

@main struct UsageTest {
  private static func checkParallelLogs(in root: URL) async throws {
    let fm = FileManager.default
    let dir = root.appendingPathComponent("sessions")
    let archive = root.appendingPathComponent("archived_sessions")
    for folder in [dir, archive] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
    let now = Date(), cal = Calendar.current
    let today = cal.startOfDay(for: now)
    let yesterday = cal.startOfDay(for: cal.date(byAdding: .day, value: -1, to: now)!)
    let expired = cal.date(byAdding: .day, value: -9, to: now)!
    let time = ISO8601DateFormatter()
    func row(_ type: String, _ payload: JSON, at date: Date) throws -> Data {
      try JSONSerialization.data(withJSONObject: [
        "timestamp": time.string(from: date), "type": type, "payload": payload,
      ] as JSON) + Data([10])
    }
    func header(_ id: String, from parent: String? = nil, version: String = "0.180.0") throws -> Data {
      var fields: JSON = ["id": id, "cli_version": version, "timestamp": time.string(from: today)]
      fields["forked_from_id"] = parent
      return try row("session_meta", fields, at: today)
    }
    func usage(_ n: Int, at date: Date) throws -> Data {
      let totals = ["input_tokens": 10 * n, "output_tokens": n, "cached_input_tokens": 6 * n]
      return try row("event_msg", ["type": "token_count", "info": ["total_token_usage": totals]], at: date)
    }
    func settings(_ id: String) throws -> Data {
      try row("event_msg", ["type": "thread_settings_applied", "thread_id": id], at: today)
    }
    let index = WeekIndex()
    let original = dir.appendingPathComponent("a.jsonl")
    let a = try header("a") + usage(1, at: expired) + usage(2, at: yesterday)
    let b = try header("b") + usage(1, at: expired) + usage(2, at: yesterday)
    try a.write(to: original)
    try b.write(to: dir.appendingPathComponent("b.jsonl"))
    try a.write(to: archive.appendingPathComponent("a-copy.jsonl"))
    var week = await index.read(root: root, now: now)
    precondition(week.total == 22 && week.cached == 12 && week.days[yesterday] == 22)
    print("PASS simultaneous identical usage in independent sessions and a renamed archive copy")

    // Codex 0.180 rewrites timestamps on thread/fork. Copied metadata and
    // usage precede the new thread's first settings event, even for a fork
    // of a fork. Only the counter baseline should survive that boundary.
    let fork = dir.appendingPathComponent("child.jsonl")
    let inherited = try header("child", from: "a") + header("a") + usage(1, at: today) + usage(2, at: today)
    try inherited.write(to: fork)
    week = await index.read(root: root, now: now)
    precondition(week.total == 22 && week.days[today] == 0)
    let append = try FileHandle(forWritingTo: fork)
    defer { try? append.close() }
    try append.seekToEnd()
    let own = try settings("child") + usage(3, at: today) + settings("child") + usage(4, at: today)
    try append.write(contentsOf: own)
    week = await index.read(root: root, now: now)
    precondition(week.days[yesterday] == 22 && week.days[today] == 22 && week.cached == 24)
    let nested = try header("grandchild", from: "child") + inherited + own + settings("grandchild")
    try nested.write(to: dir.appendingPathComponent("grandchild.jsonl"))
    week = await index.read(root: root, now: now)
    precondition(week.total == 44 && week.input == 40 && week.output == 4 && week.days[today] == 22)
    print("PASS fork replay, expired parent counters, appended settings and nested forks")

    // Codex 0.130 retained turn IDs, but didn't write settings after
    // replaying the parent. A newer CLI can add those on a later resume.
    let legacy = root.appendingPathComponent("legacy")
    let files = legacy.appendingPathComponent("sessions")
    try fm.createDirectory(at: files, withIntermediateDirectories: true)
    func turn(_ id: String, at date: Date) throws -> Data {
      try row("event_msg", ["type": "task_started", "turn_id": id], at: date)
    }
    let first = UUID().uuidString, second = UUID().uuidString
    let parent = try header("old") + turn(first, at: yesterday) + usage(1, at: yesterday)
    let replay = try header("old-child", from: "old", version: "0.130.0") + header("old")
      + turn(first, at: today) + usage(1, at: today)
    let live = try turn(second, at: today) + usage(2, at: today) + settings("old-child")
    try (replay + live).write(to: files.appendingPathComponent("child.jsonl"))
    try parent.write(to: files.appendingPathComponent("original.jsonl"))
    week = await WeekIndex().read(root: legacy, now: now)
    precondition(week.days[yesterday] == 11 && week.days[today] == 11 && week.total == 22)
    // 0.146 had a settings event without a thread_id. With the parent
    // file gone, the copied turn's original start still predates the fork.
    let oldStart = try row("event_msg", [
      "type": "task_started", "turn_id": UUID().uuidString, "started_at": Int(expired.timeIntervalSince1970),
    ], at: today)
    let oldSettings = try row("event_msg", ["type": "thread_settings_applied"], at: today)
    let other = try header("other", from: "gone", version: "0.146.0") + header("gone")
    let tail = try turn(UUID().uuidString, at: today) + usage(11, at: today)
    try (other + oldStart + usage(10, at: today) + oldSettings + tail)
      .write(to: files.appendingPathComponent("other.jsonl"))
    week = await WeekIndex().read(root: legacy, now: now)
    precondition(week.days[today] == 22 && week.total == 33 && week.cached == 18)
    print("PASS legacy fork turn identity, original day and later CLI upgrade")
  }

  private static func checkLargeRows(in root: URL) async throws {
    let fm = FileManager.default
    let dir = root.appendingPathComponent("sessions")
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("test.jsonl")
    let today = Calendar.current.startOfDay(for: Date())
    let time = ISO8601DateFormatter()
    func row(_ n: Int, at date: Date? = nil) throws -> Data {
      let stamp = time.string(from: date ?? today)
      let totals = ["input_tokens": n * 10, "output_tokens": n, "cached_input_tokens": n * 6,
        "total_tokens": n * 11, "reasoning_output_tokens": 0]
      let info: JSON = ["total_token_usage": totals, "last_token_usage": totals]
      let payload: JSON = ["type": "token_count", "info": info]
      return try JSONSerialization.data(withJSONObject: ["timestamp": stamp, "payload": payload] as JSON,
        options: .sortedKeys) + Data([10])
    }
    let original = try row(2), replacement = try row(3)
    precondition(original.count == replacement.count &&
      original.prefix(200).range(of: Data("\"token_count\"".utf8)) == nil)
    let index = WeekIndex()
    try original.write(to: url)
    try fm.setAttributes([.modificationDate: today], ofItemAtPath: url.path)
    var week = await index.read(root: root)
    precondition(week.total == 22)
    // Simulate a restore that preserves both mtime and byte count.
    let restored = dir.appendingPathComponent("replacement")
    try replacement.write(to: restored)
    try fm.setAttributes([.modificationDate: today], ofItemAtPath: restored.path)
    try fm.removeItem(at: url)
    try fm.moveItem(at: restored, to: url)
    week = await index.read(root: root)
    precondition(week.total == 33 && week.cached == 18)

    let writer = try FileHandle(forWritingTo: url)
    defer { try? writer.close() }
    let sameSize = try row(4)
    precondition(sameSize.count == replacement.count)
    try writer.truncate(atOffset: 0)
    try writer.write(contentsOf: sameSize)
    try fm.setAttributes([.modificationDate: today], ofItemAtPath: url.path)
    week = await index.read(root: root)
    precondition(week.total == 44)
    // This restore keeps the descriptor open and grows past the old EOF.
    // A size-only check would mistake it for an append and keep 44 tokens.
    try writer.truncate(atOffset: 0)
    try writer.write(contentsOf: Data("{\"text\":\"".utf8) + Data(repeating: 66, count: 4096)
      + Data("\"}\n".utf8) + replacement)
    week = await index.read(root: root)
    precondition(week.total == 33 && week.cached == 18)
    let checked = await index.verificationBytes
    _ = await index.read(root: root)
    let unchanged = await index.verificationBytes
    precondition(checked > 0 && checked <= 128 && unchanged == checked)
    print("PASS in-place restores, preserved mtime and no verification reads for unchanged files")
    try writer.seekToEnd()
    try writer.write(contentsOf: Data("{\"payload\":{\"type\":\"image\",\"data\":\"".utf8))
    try writer.write(contentsOf: Data(repeating: 65, count: 2 << 20))
    _ = await index.read(root: root)
    let before = await index.bytesRead
    let initialCheck = await index.verificationBytes
    for _ in 0..<4 {
      try writer.write(contentsOf: Data([65]))
      week = await index.read(root: root)
      precondition(week.total == 33)
    }
    let after = await index.bytesRead
    let checks = await index.verificationBytes - initialCheck
    precondition(after - before == 4 && checks > 0 && checks <= 4 * 256)
    let badUsage: JSON = ["input_tokens": Int.max, "output_tokens": 1]
    let bad: JSON = ["timestamp": time.string(from: today), "payload": [
      "type": "token_count", "info": ["total_token_usage": badUsage],
    ] as JSON]
    try writer.write(contentsOf: Data("\"}}\n\u{0}\n".utf8) + JSONSerialization.data(withJSONObject: bad)
      + Data([10]) + row(4))
    week = await index.read(root: root)
    precondition(week.total == 44 && week.cached == 24 && week.days[today] == 44)
    print("PASS reordered token fields, same-size restore and bounded reads across an unfinished image")

    let cal = Calendar.current
    let next = cal.startOfDay(for: cal.date(byAdding: .day, value: 7, to: today)!)
    let oldBytes = await index.bytesRead
    let later = try row(5, at: next)
    try writer.write(contentsOf: later)
    try fm.setAttributes([.modificationDate: next], ofItemAtPath: url.path)
    week = await index.read(root: root, now: next)
    let newBytes = await index.bytesRead
    precondition(newBytes - oldBytes == later.count && week.days.count == 7)
    precondition(week.total == 11 && week.days[next] == 11 && week.cached == 6)
    week = await index.read(root: root, now: today)
    precondition(week.total == 44 && week.days.count == 7 && week.days[today] == 44)
    print("PASS seven-day rollover keeps counters, reads only new records and handles clock reversal")

    // September 8 began at 01:00 in Santiago. Extending that hour to
    // subsequent dates used to add six extra empty columns to this chart.
    var zone = Calendar(identifier: .gregorian)
    zone.timeZone = TimeZone(identifier: "America/Santiago")!
    let anchor = time.date(from: "2024-09-14T15:00:00Z")!
    let probe = root.appendingPathComponent("dst")
    let sessions = probe.appendingPathComponent("sessions")
    try fm.createDirectory(at: sessions, withIntermediateDirectories: true)
    let shifted = sessions.appendingPathComponent("week.jsonl")
    var records = Data()
    for n in 1...7 {
      records.append(try row(n, at: zone.date(byAdding: .day, value: n - 7, to: anchor)!))
    }
    try records.write(to: shifted)
    try fm.setAttributes([.modificationDate: anchor], ofItemAtPath: shifted.path)
    week = await WeekIndex().read(root: probe, now: anchor, calendar: zone)
    precondition(week.days.count == 7 && week.days.values.allSatisfy { $0 == 11 })
    print("PASS seven local days across a skipped midnight")
  }

  private static func checkHistoricUsage(in root: URL) throws {
    // usage.sh sets CODEX_HOME to this temporary directory.
    let fm = FileManager.default
    let name = UUID().uuidString + ".jsonl"
    let log = root.appendingPathComponent("sessions").appendingPathComponent(name)
    let archived = root.appendingPathComponent("archived_sessions").appendingPathComponent(name)
    let outside = root.appendingPathComponent(name)
    defer { for url in [log, archived, outside] { try? fm.removeItem(at: url) } }
    let totals = ["input_tokens": 580, "output_tokens": 97, "cached_input_tokens": 200, "total_tokens": 677]
    let info: JSON = ["total_token_usage": totals, "last_token_usage": ["total_tokens": 31],
      "model_context_window": 250000]
    let payload: JSON = ["type": "token_count", "info": info]
    var bytes = try JSONSerialization.data(withJSONObject: ["payload": payload], options: .sortedKeys)
    precondition(bytes.prefix(200).range(of: Data("\"token_count\"".utf8)) == nil)
    // The real token row straddles the reverse reader's first block.
    bytes.append(Data("\n{\"payload\":{\"type\":\"token_count\",\"info\":{}}}\n".utf8))
    bytes.append(Data("{\"payload\":{\"type\":\"other\",\"name\":\"token_count\",\"info\":{\"model_context_window\":1}}}\n".utf8))
    bytes.append(Data(repeating: 65, count: 262144 - bytes.count + 50))
    try bytes.write(to: log)
    let latest = HistoricUsage.latest(log.path)
    precondition(latest?.used == 31 && latest?.limit == 250000 && latest?.total == 677)
    try fm.moveItem(at: log, to: archived)
    precondition(HistoricUsage.latest(archived.path)?.total == 677)
    try bytes.write(to: outside)
    try fm.createSymbolicLink(at: log, withDestinationURL: outside)
    precondition(HistoricUsage.latest(outside.path) == nil && HistoricUsage.latest(log.path) == nil)
    print("PASS custom Codex home, archived usage, reverse block boundary and rejected symlink escape")
  }
  @MainActor static func main() async throws {
    let monthNow = ISO8601DateFormatter().date(from: "2026-12-27T17:00:00Z")!
    let rows: [JSON] = [
      ["startDate": "2026-11-28", "tokens": 77],
      ["startDate": "2026-11-29", "tokens": 0],
      ["startDate": "2026-12-27", "tokens": 3_000_000_000],
      ["startDate": "2026-12-27", "tokens": 3_000_000_000],
      ["startDate": "2026-12-29", "tokens": 88]
    ]
    let month = AccountMonth(["dailyUsageBuckets": rows], now: monthNow, zone: TimeZone(secondsFromGMT: 28800)!)!
    precondition(month.days.count == 30 && month.days.first?.tokens == 0)
    precondition(month.days.last?.id == "2026-12-28" && month.days.last?.tokens == nil)
    precondition(month.reported == 2 && month.total == 3_000_000_000)
    precondition(AccountMonth([:]) == nil)
    print("PASS account month, local midnight, sparse dates, duplicate rows and large totals")
    for invalid: Any in [true, -1, 2.5, NSNull(), "12"] {
      let bad: [JSON] = [["startDate": "2026-12-27", "tokens": invalid]]
      precondition(AccountMonth(["dailyUsageBuckets": bad], now: monthNow) == nil)
    }
    for n in [2, Int.max] {
      let bad: [JSON] = [["startDate": "2026-12-27", "tokens": 1],
        ["startDate": n == 2 ? "2026-12-27" : "2026-12-26", "tokens": n]]
      precondition(AccountMonth(["dailyUsageBuckets": bad], now: monthNow) == nil)
    }
    let empty = AccountMonth(["dailyUsageBuckets": [JSON]()])!
    precondition(empty.reported == 0 && empty.days.allSatisfy { $0.tokens == nil })
    print("PASS missing month, malformed usage, conflicting dates and overflow")
    #if !USAGE_LOG_TEST && !USAGE_HEADLESS_TEST
      _ = NSApplication.shared
    #endif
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
    try await checkParallelLogs(in: root.appendingPathComponent("parallel"))
    try await checkLargeRows(in: root.appendingPathComponent("edge"))
    try checkHistoricUsage(in: root)
    #if !USAGE_LOG_TEST
    let crossing = Meter(root: root, snapshot: { preconditionFailure("local rollover requested an account") })
    let beforeMidnight = today.addingTimeInterval(-1)
    await crossing.readLocal(now: beforeMidnight)
    precondition(crossing.localUpdated == beforeMidnight && crossing.week?.days[today] == nil)
    for _ in 0..<200 where crossing.week?.days[today] == nil {
      try await Task.sleep(for: .milliseconds(20))
    }
    precondition(crossing.week?.days[today] == 22 && crossing.week?.days.count == 7)
    print("PASS a scan across midnight advances the chart without a file event or account request")
    @MainActor final class Fixture {
      var calls = 0, fail = false
      var malformed = false
      var hold = false
      var resume: CheckedContinuation<Void, Never>?
      let reset = Int(Date().timeIntervalSince1970) + 60 * 60 * 48
      func reply() async throws -> JSON {
        calls += 1
        if hold { await withCheckedContinuation { resume = $0 } }
        try await Task.sleep(for: .milliseconds(100))
        if fail { throw Issue("offline") }
        if malformed { return ["rateLimits": ["primary": ["usedPercent": 125, "windowDurationMins": 300]]] }
        return [
          "rateLimits": [
            "primary": ["windowDurationMins": 300, "usedPercent": 13 + calls, "resetsAt": reset],
            "secondary": ["windowDurationMins": 10080, "usedPercent": 7, "resetsAt": reset],
            "limitId": "codex",
          ] as JSON
        ]
      }
    }
    do {
      let service = Fixture()
      let meter = Meter(root: root, buckets: {
        _ = try await service.reply()
        return ["dailyUsageBuckets": [JSON]()]
      })
      service.hold = true
      let stale = Task { await meter.readMonth() }
      for _ in 0..<100 where service.resume == nil { try await Task.sleep(for: .milliseconds(10)) }
      guard let release = service.resume else { throw Issue("month request missing") }
      await meter.readMonth()
      precondition(service.calls == 1 && meter.monthLoading)
      meter.invalidateAccount()
      service.hold = false
      release.resume()
      await stale.value
      precondition(meter.month == nil && !meter.monthLoading && !meter.monthFailed)
      service.fail = true
      await meter.readMonth()
      precondition(meter.monthFailed && meter.month == nil)
      service.fail = false
      await meter.readMonth()
      precondition(!meter.monthFailed && meter.month?.reported == 0)
      print("PASS shared month request, stale account response, offline failure and retry")
    }
    do {
      let startup = Fixture()
      let meter = Meter(root: root, snapshot: { try await startup.reply() })
      let tab = Chat(.codex, nil, root.path)
      tab.meter = meter
      let quota: JSON = ["rateLimits": ["primary": ["windowDurationMins": 300, "usedPercent": 97]]]
      startup.hold = true
      meter.start()
      defer { meter.setSuspended(true) }
      for _ in 0..<100 where startup.resume == nil { try await Task.sleep(for: .milliseconds(10)) }
      guard let release = startup.resume else { throw Issue("missing startup snapshot") }
      tab.event("account/updated", ["authMode": "chatgpt"], nil)
      tab.event("account/rateLimits/updated", quota, nil)
      precondition(meter.updated == nil && meter.limits.isEmpty)
      startup.hold = false
      startup.fail = true
      release.resume()
      for _ in 0..<150 where !meter.unavailable { try await Task.sleep(for: .milliseconds(10)) }
      tab.event("account/rateLimits/updated", quota, nil)
      precondition(startup.calls == 2 && meter.unavailable && meter.updated == nil && meter.limits.isEmpty)
      startup.fail = false
      await meter.refresh()
      precondition(meter.limits.map(\.used) == [16, 7])
      tab.event("account/rateLimits/updated", quota, nil)
      precondition(meter.limits.map(\.used) == [97, 7])
      print("PASS startup login change blocks stale pushes until the next successful snapshot")
    }
    do {
      let offline = Fixture()
      let meter = Meter(root: root, snapshot: { try await offline.reply() })
      offline.hold = true
      offline.fail = true
      meter.setSuspended(true)
      meter.start()
      defer { meter.setSuspended(true) }
      meter.receive("account/rateLimits/updated",
        ["rateLimits": ["primary": ["windowDurationMins": 300, "usedPercent": 64]]])
      meter.setSuspended(false)
      for _ in 0..<100 where offline.resume == nil { try await Task.sleep(for: .milliseconds(10)) }
      guard let release = offline.resume else { throw Issue("short window blocked initial snapshot") }
      meter.receive("account/rateLimits/updated", ["rateLimits": ["primary": ["usedPercent": 65]]])
      offline.hold = false
      release.resume()
      for _ in 0..<100 where !meter.unavailable { try await Task.sleep(for: .milliseconds(10)) }
      precondition(offline.calls == 1 && meter.unavailable && meter.limits.first?.used == 65)
      meter.receive("account/rateLimits/updated", ["rateLimits": ["primary": ["usedPercent": 66]]])
      precondition(meter.limits.map(\.used) == [66] && meter.unavailable)
      offline.fail = false
      meter.reconcile(now: Date().addingTimeInterval(60))
      try await Task.sleep(for: .milliseconds(50))
      precondition(offline.calls == 1)
      meter.receive("account/rateLimits/updated", ["rateLimits": ["primary": ["usedPercent": 67]]])
      for _ in 0..<3 { meter.reconcile(now: Date().addingTimeInterval(130)) }
      for _ in 0..<100 where meter.unavailable { try await Task.sleep(for: .milliseconds(10)) }
      precondition(offline.calls == 2 && !meter.unavailable && meter.limits.map(\.used) == [15, 7])
      print("PASS primary-only pushes retain the throttled retry for a missing weekly window")
    }
    let f = Fixture()
    let usage = Fixture()
    let m = Meter(root: root, snapshot: { try await f.reply() }, buckets: {
      _ = try await usage.reply()
      return ["dailyUsageBuckets": [JSON]()]
    })
    let c = Chat(.codex, nil, root.path)
    c.meter = m
    func push(_ n: Int) {
      c.event(
        "account/rateLimits/updated", ["rateLimits": ["secondary": ["usedPercent": n]] as JSON], nil
      )
    }
    f.hold = true
    m.start()
    m.start()
    for _ in 0..<100 where f.resume == nil { try await Task.sleep(for: .milliseconds(10)) }
    guard let first = f.resume else { throw Issue("missing initial snapshot") }
    f.resume = nil
    f.hold = false
    push(62)
    push(63)
    push(120)
    precondition(m.limits.isEmpty)
    first.resume()
    for _ in 0..<100 where m.loading || m.week == nil { try await Task.sleep(for: .milliseconds(10)) }
    precondition(f.calls == 1 && m.limits.map(\.used) == [14, 63] && m.week?.total == 22)
    precondition(m.limits.last?.reset == Date(timeIntervalSince1970: Double(f.reset)))
    print("PASS first snapshot supplies the duration and reset for a newer sparse push")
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
    #if USAGE_HEADLESS_TEST
    for _ in 0..<3 { await m.readMonth() }
    push(11)
    precondition(f.calls == reads)
    precondition(usage.calls == 3 && m.month?.reported == 0)
    precondition(NSApp == nil || NSApp.windows.allSatisfy { !$0.isVisible })
    print("PASS 3 fixture month reads and 0 extra quota requests without AppKit windows")
    #else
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
    precondition(usage.calls == 3 && m.month?.reported == 0)
    print("PASS 3 panel mounts, 3 monthly reads, 0 extra quota requests")
    #endif
    f.fail = false
    m.reconcile(now: Date().addingTimeInterval(300))
    try await Task.sleep(for: .milliseconds(180))
    precondition(f.calls == reads)
    f.hold = true
    m.reconcile(now: Date().addingTimeInterval(910))
    for _ in 0..<100 where f.resume == nil { try await Task.sleep(for: .milliseconds(10)) }
    guard let retry = f.resume else { throw Issue("missing scheduled snapshot") }
    f.resume = nil
    f.hold = false
    let sibling = Chat(.codex, nil, root.path)
    sibling.meter = m
    let login = m.account
    sibling.event("account/updated", ["authMode": "chatgpt"], nil)
    c.event("account/rateLimits/updated",
      ["rateLimits": ["primary": ["windowDurationMins": 300, "usedPercent": 92]]], nil)
    precondition(m.account == login && m.limits.isEmpty && m.updated == nil)
    retry.resume()
    for _ in 0..<150 where m.limits.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    precondition(f.calls == reads + 2 && m.limits.first?.used == 13 + f.calls)
    push(16)
    precondition(m.limits.last?.used == 16)
    print("PASS another CLI invalidates the snapshot without disabling this tab's quota updates")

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
    let account = m.account
    let oldQuota: JSON = ["rateLimits": ["primary": ["windowDurationMins": 300, "usedPercent": 93]]]
    c.event("account/rateLimits/updated", oldQuota, nil)
    c.event("account/updated", ["authMode": "chatgpt"], nil)
    precondition(m.account == account && m.limits.isEmpty && m.updated == nil)
    let beforeOldLog = m.logRevision
    c.event("turn/completed", [:], nil)
    precondition(m.logRevision == beforeOldLog + 1)
    resume.resume()
    await stale.value
    precondition(f.calls == beforeLogin + 1 && m.limits.isEmpty && m.updated == nil)
    m.setSuspended(false)
    m.reconcile()
    m.reconcile()
    for _ in 0..<100 where m.limits.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    precondition(f.calls == beforeLogin + 2 && m.limits.first?.used == 13 + f.calls)
    c.event("account/rateLimits/updated", oldQuota, nil)
    precondition(m.limits.first?.used == 13 + f.calls)
    print("PASS late snapshot and old quota pushes ignored, local activity retained and wake events coalesced")

    let fresh = Chat(.codex, nil, root.path)
    fresh.meter = m
    f.hold = true
    let delayed = Task { await m.refresh() }
    for _ in 0..<100 where f.resume == nil { try await Task.sleep(for: .milliseconds(10)) }
    guard let release = f.resume else { throw Issue("missing delayed quota snapshot") }
    f.resume = nil
    f.hold = false
    fresh.event("account/rateLimits/updated",
      ["rateLimits": ["primary": ["windowDurationMins": 600, "usedPercent": 71]]], nil)
    release.resume()
    await delayed.value
    precondition(m.limits.map(\.minutes) == [600, 10080] && m.limits.first?.reset == nil)
    precondition(m.limits.map { UsageStrip.durationLabel($0.minutes) } == ["10h", "7d"])
    precondition(UsageStrip.durationLabel(45) == "45m" && UsageStrip.durationLabel(300) == "5h")
    precondition(UsageStrip.contextPercent(used: Int.max, capacity: 1) == 100)
    precondition(UsageStrip.contextPercent(used: 29, capacity: 100) == 29)
    precondition(UsageStrip.contextPercent(used: -1, capacity: 100) == nil)
    precondition(UsageStrip.contextPercent(used: 1, capacity: 0) == nil)
    print("PASS quota labels reflect the actual windows and invalid context cannot overflow")
    fresh.event("account/rateLimits/updated", ["rateLimits": ["primary": ["usedPercent": 72]]], nil)
    precondition(m.limits.map(\.used) == [72, 7])
    f.malformed = true
    let good = m.updated
    await m.refresh()
    precondition(m.unavailable && m.updated == good && m.limits.map(\.used) == [72, 7])
    fresh.event("account/rateLimits/updated",
      ["rateLimits": ["primary": ["windowDurationMins": 10080, "usedPercent": 12]]], nil)
    precondition(m.limits.count == 1 && m.limits.first?.used == 12 &&
      m.limits.first?.reset == Date(timeIntervalSince1970: Double(f.reset)))
    print("PASS changed quota durations, delayed snapshot, sparse push, duplicate slots and malformed reply")
    #endif
  }
}
