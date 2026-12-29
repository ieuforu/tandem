import Darwin
import Foundation

// Exercise the production event handler and timer fallback. No NSApplication,
// windows, transport, account refresh, saved workspace or display measurements.
@MainActor @main final class SoakTest {
  private struct WeakChat { weak var chat: Chat? }
  private struct Sample {
    let uptime = ProcessInfo.processInfo.systemUptime
    let cpu = Double(clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)) / 1e9
    let process = SamplingSnapshot.capture()
    let rss, peak: Double

    init() throws {
      var info = task_vm_info_data_t()
      var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
      let result = withUnsafeMutablePointer(to: &info) { p in
        p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
          task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
      }
      guard result == KERN_SUCCESS else { throw Issue("task_info failed: \(result)") }
      rss = Double(info.resident_size) / 1_048_576
      peak = Double(info.resident_size_peak) / 1_048_576
    }
  }

  private let model = Model() // Never start the workspace or open an RPC.
  private let lanes = 8
  private let long = CommandLine.arguments.dropFirst().first == "8h"
  private var groups = 0, turns = 0, switches = 0, deltas = 0, background = 0, suspended = 0
  private var delayedPhases = 0

  static func main() async {
    do { try await SoakTest().run() }
    catch { print("FAIL", error.localizedDescription); exit(1) }
  }

  private func run() async throws {
    let start = try Sample(), seconds: Double = long ? 28_800 : 8
    var last = start
    print("HEADLESS lanes=\(lanes) target_awake_s=\(Int(seconds)) baseline_rss_MiB=\(start.rss)")
    fflush(nil)
    // Finish the last group even at the deadline. Keep history size fixed
    // across samples so an expanding fixture cannot masquerade as a leak.
    repeat {
      let (refs, live) = try await replay()
      try await Task.sleep(for: .milliseconds(150))
      let retained = refs.filter { $0.chat != nil }.count
      guard retained == 0 else { throw Issue("group \(groups): retained \(retained) closed chats") }
      groups += 1
      let now = try Sample()
      let dt = now.uptime - last.uptime, elapsed = now.uptime - start.uptime
      let done = elapsed >= seconds
      if !long || done || groups == 1 || dt >= 60 {
        var counters = [String]()
        if let a = last.process.wakeups, let b = now.process.wakeups, b >= a {
          counters.append("interval_interrupt_wakeups=\(b - a)")
        }
        if let before = start.process.footprint, let after = now.process.footprint {
          counters.append(String(format: "footprint_MiB=%.2f delta_MiB=%+.2f", after, after - before))
        }
        print(done ? "PASS" : "SAMPLE", "groups=\(groups) turns=\(turns) switches=\(switches)",
          "deltas=\(deltas) detached=\(background) suspended=\(suspended)",
          "delayed_phases=\(delayedPhases) retained=\(retained)",
          String(format: "awake_s=%.2f cpu_s=%.4f interval_cpu_pct=%.2f live_rss_MiB=%.2f closed_rss_MiB=%.2f peak_rss_MiB=%.2f",
            elapsed, now.cpu - start.cpu, (now.cpu - last.cpu) * 100 / dt, live.rss, now.rss, now.peak),
          counters.joined(separator: " "))
        fflush(nil)
        last = now
      }
      if done { return }
    } while true
  }

  private func replay() async throws -> ([WeakChat], Sample) {
    let cwd = NSHomeDirectory()
    model.tabs = (0..<lanes).map { i in
      let session = Session(id: "s\(groups)-\(i)", title: "fixture", cwd: cwd)
      let chat = Chat(.codex, session, cwd)
      chat.workspace = model
      return chat
    }
    defer {
      model.chat = nil
      for chat in model.tabs { chat.close() }
      model.tabs = []
    }
    let tabs = model.tabs
    model.chat = tabs[0]
    var replies = Array(repeating: [String](), count: lanes)
    for turn in 0..<2 {
      let id = "t\(turn)"
      for (i, chat) in tabs.enumerated() {
        chat.running = true
        chat.event("turn/started", ["threadId": chat.sessionID, "turn": ["id": id]], nil)
        chat.event("item/started", ["threadId": chat.sessionID, "turnId": id,
          "item": ["id": "a", "type": "agentMessage", "text": ""]], nil)
        replies[i].append("")
      }

      func append(_ i: Int, _ chunk: String) {
        let chat = tabs[i]
        chat.event("item/agentMessage/delta", ["threadId": chat.sessionID, "turnId": id,
          "itemId": "a", "delta": chunk], nil)
        replies[i][turn] += chunk
        deltas += 1
        if model.workspaceSuspended { suspended += 1 }
        else if model.chat !== chat { background += 1 }
      }
      func check(_ phase: String) throws {
        for (i, chat) in tabs.enumerated() {
          guard chat.lines.count == replies[i].count, chat.lines.enumerated().allSatisfy({ j, row in
            row.id == "t\(j)/a" && row.kind == .agent && row.text.utf8.elementsEqual(replies[i][j].utf8)
          }) else {
            let actual = chat.lines.last?.text ?? "", expected = replies[i][turn]
            let common = zip(actual.utf8, expected.utf8).prefix { $0.0 == $0.1 }.count
            throw Issue("\(phase) mismatch: \(chat.sessionID) \(id) actual=\(actual.utf8.count) expected=\(expected.utf8.count) prefix=\(common)")
          }
        }
      }

      for phase in 0..<3 {
        model.setWorkspaceSuspended(phase == 1)
        for tick in 0..<lanes {
          for part in 0..<(long ? 1 : 4) {
            for i in tabs.indices {
              append(i, "\(i).\(turn).\(phase).\(tick).\(part) 中文👩🏽")
              append(i, "\u{200D}💻e")
              append(i, "\u{301}\r")
              append(i, "\n")
            }
          }
          if !model.workspaceSuspended {
            model.chat = tabs[(tick + 1) % lanes] // Switch while batches are pending.
            switches += 1
          }
          try await Task.sleep(for: .milliseconds(long ? 250 : 16))
        }
        // Allow for timer coalescing under load. Count slow phases separately,
        // but always require complete automatic delivery before any terminal event.
        try await Task.sleep(for: .milliseconds(150))
        for attempt in 0..<20 {
          guard tabs.indices.contains(where: {
            (tabs[$0].lines.last?.text.utf8.count ?? 0) < replies[$0][turn].utf8.count
          }) else { break }
          if attempt == 0 { delayedPhases += 1 }
          try await Task.sleep(for: .milliseconds(40))
        }
        try check("stream phase \(phase)")
      }

      // No final item snapshot that could repair a lost suffix.
      for (i, chat) in tabs.enumerated() {
        append(i, "尾\(i)")
        chat.event("turn/completed", ["threadId": chat.sessionID,
          "turn": ["id": id, "status": "completed"]], nil)
        guard !chat.running, chat.lastStatus == "completed", chat.lastTurnID == id,
          !chat.rpc.connected else { throw Issue("unexpected terminal state: \(chat.sessionID) \(id)") }
        turns += 1
      }
      try check("terminal")
      let revisions = tabs.map(\.revision)
      try await Task.sleep(for: .milliseconds(150))
      try check("settled")
      guard revisions == tabs.map(\.revision) else { throw Issue("late commit after completion") }
    }
    return (tabs.map { WeakChat(chat: $0) }, try Sample())
  }
}
