import Foundation
#if LIVE
  @testable import TandemCore
#endif

#if !LEGACY_COMPACTION && !LEGACY_SESSION_WRITER
// A snapshot of one model request. The thread's cumulative usage is never
// a denominator, and cached input and reasoning are subsets, not extra tokens.
struct ContextReport: Sendable {
  struct Usage: Equatable, Sendable {
    var used: Int?, capacity: Int?, input: Int?, cached: Int?, output: Int?, reasoning: Int?

    @MainActor static func snapshot(_ chat: Chat) -> Self {
      var value = Self(used: chat.contextUsed.flatMap { $0 >= 0 ? $0 : nil },
        capacity: chat.contextMax.flatMap { $0 > 0 ? $0 : nil })
      #if !LEGACY_CONTEXT_DETAILS
        if let details = chat.contextDetails {
          value.input = details.input
          value.cached = details.cached
          value.output = details.output
          value.reasoning = details.reasoning
        }
      #endif
      return value
    }

    func untilThreshold(_ percent: Int) -> Int? {
      guard let used, let capacity, (1...100).contains(percent) else { return nil }
      let target = capacity / 100 * percent + (capacity % 100 * percent + 99) / 100
      return max(0, target - used)
    }
  }

  struct Part: Identifiable, Sendable {
    let kind: ContextRecords.Kind?
    let tokens: Int
    var id: String { kind?.rawValue ?? "unassigned" }
  }

  struct Tool: Identifiable, Sendable {
    let name: String
    var calls: [Int] = []
    var tokens = 0
    var id: String { name }
  }

  let usage: Usage
  let parts: [Part]
  let tools: [Tool]
  let partial: Bool
  let compacted: Bool
  let scaled: Bool

  init(usage: Usage, records: ContextRecords) {
    var usage = usage
    #if LEGACY_CONTEXT_DETAILS
      // The live host predates the per-request counters. Never splice in a
      // historical breakdown when the file has not caught up with the server.
      let last = records.lastUsage
      if let used = usage.used, last["total_tokens"] == used {
        usage.input = last["input_tokens"]
        usage.cached = last["cached_input_tokens"]
        usage.output = last["output_tokens"]
        usage.reasoning = last["reasoning_output_tokens"]
      }
    #endif
    self.usage = usage
    partial = records.partial
    compacted = records.compacted
    let entries = ContextRecords.Kind.allCases.compactMap { kind -> Part? in
      guard let size = records.counts[kind], size > 0 else { return nil }
      return Part(kind: kind, tokens: size)
    }
    let sum = entries.reduce(0.0) { $0 + Double($1.tokens) }
    let budget = usage.used ?? Int.max
    let adjust = sum > Double(budget)
    scaled = adjust
    // Only shrink oversized text estimates. Never inflate a short, paged
    // transcript to fill the window. The unobservable remainder stays gray.
    var available = budget
    var slices = [Part]()
    for item in entries {
      let size = adjust ? Int(Double(item.tokens) / sum * Double(budget)) : item.tokens
      let n = min(size, available)
      if n > 0 { slices.append(Part(kind: item.kind, tokens: n)) }
      available -= n
    }
    if usage.used != nil && available > 0 { slices.append(Part(kind: nil, tokens: available)) }
    parts = slices
    let limit = slices.first { $0.kind == .output }?.tokens ?? 0
    var groups: [String: Tool] = [:]
    var before = 0, accounted = 0
    let raw = max(1, records.counts[.output] ?? 0)
    for call in records.calls {
      // Round cumulative boundaries so the per-call bars sum to the output slice.
      before += min(raw - before, max(0, call.tokens))
      let end = before == raw ? limit : Int(Double(before) / Double(raw) * Double(limit))
      let size = end - accounted
      accounted = end
      let name = call.name.isEmpty ? "其他工具" : call.name
      groups[name, default: Tool(name: name)].calls.append(size)
      groups[name]?.tokens += size
    }
    tools = groups.values.sorted {
      if $0.tokens != $1.tokens { return $0.tokens > $1.tokens }
      if $0.calls.count != $1.calls.count { return $0.calls.count > $1.calls.count }
      return $0.name < $1.name
    }
  }

  // Loading the inspector never starts a CLI, resumes a thread or reads
  // another tab's history. Newer hosts already have the validated path.
  @MainActor static func read(_ chat: Chat) async -> Self? {
    let id = chat.sessionID, account = chat.meter?.account, rpc = chat.rpc
    func current() -> Bool {
      !Task.isCancelled && chat.codex && !chat.ended && !chat.requiresAccountConfirmation
        && !chat.archiving && chat.rpc === rpc && chat.sessionID.utf8.elementsEqual(id.utf8)
        && chat.meter?.account == account && (chat.workspace == nil || chat.workspace?.chat === chat)
    }
    guard current() else { return nil }
    var path = ""
    #if LEGACY_CONTEXT_DETAILS
      if !id.isEmpty, chat.ready, rpc.connected,
        let thread = try? await rpc.call("thread/read", ["threadId": id, "includeTurns": false],
          timeout: 3).obj("thread"), thread.str("id").utf8.elementsEqual(id.utf8) {
        path = thread.str("path")
      }
    #else
      path = chat.contextLogPath
    #endif
    guard current() else { return nil }
    let usage = Usage.snapshot(chat)
    // Keep a bounded tail as a fallback for remote and detached threads.
    // Don't hold the entire copy-on-write transcript while it is streaming.
    let tail = Array(chat.lines.suffix(2048))
    let job = Task.detached(priority: .utility) { [path] in
      let saved = path.isEmpty || id.isEmpty ? nil : ContextRecords.read(path: path, threadID: id)
      return ContextReport(usage: usage, records: saved ?? visibleRows(tail))
    }
    let result = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
    #if !LEGACY_CONTEXT_DETAILS
      guard chat.contextLogPath.utf8.elementsEqual(path.utf8) else { return nil }
    #endif
    return current() ? result : nil
  }

  static func visibleRows(_ rows: [Line]) -> ContextRecords {
    var record = ContextRecords()
    record.partial = true
    var budget = 4 * 1024 * 1024
    for row in rows.reversed() {
      if Task.isCancelled { break }
      if row.kind == .tool && row.label == "contextCompaction" {
        record.compacted = true
        break
      }
      let bytes = row.text.utf8
      guard bytes.count <= budget else { continue }
      budget -= bytes.count
      switch row.kind {
      case .user: record.counts[.user, default: 0] += ContextRecords.estimate(row.text)
      case .agent: record.counts[.assistant, default: 0] += ContextRecords.estimate(row.text)
      case .tool:
        guard let tool = row.activity else { continue }
        let label: String, output: String
        if tool.kind == .shell {
          switch tool.actions.first {
          case .read: label = "读取文件"
          case .search: label = "搜索文件"
          case .list: label = "列出目录"
          default: label = "终端命令"
          }
          let offset = Int(row.commandHeaderBytes)
          guard offset > 0 && offset <= bytes.count else { continue }
          output = String(decoding: bytes.dropFirst(offset), as: UTF8.self)
          record.counts[.assistant, default: 0] += ContextRecords.estimate(
            String(decoding: bytes.prefix(offset), as: UTF8.self))
        } else if tool.external != nil || row.label == "functionCallOutput" {
          label = String(tool.title.prefix(64))
          // A progress update or the function name/status alone is not a return value.
          if tool.state != .active, let end = bytes.firstIndex(of: 10) {
            output = String(decoding: bytes[bytes.index(after: end)...], as: UTF8.self)
          } else {
            output = ""
          }
        } else {
          // Localized status strings, previews and file diffs aren't tool output.
          continue
        }
        let size = ContextRecords.estimate(output)
        record.counts[.output, default: 0] += size
        record.calls.append(.init(name: label, tokens: size))
      }
    }
    record.calls.reverse()
    return record
  }
}
#endif
