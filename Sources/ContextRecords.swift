import Foundation

// Context estimates and bounded display metadata are read off the main thread.
struct ContextRecords: Sendable {
  enum Kind: String, CaseIterable, Sendable {
    case system, tools, instructions, user, assistant, output, summary
  }
  struct Call: Sendable {
    let name: String
    let tokens: Int
  }
  var counts: [Kind: Int] = [:]
  var calls: [Call] = []
  var compacted = false
  var partial = false
  var lastUsage: [String: Int] = [:]

  static func estimate(_ text: String) -> Int {
    // Roughly four ASCII bytes or one CJK scalar per token.
    var units = 0
    for byte in text.utf8 {
      if byte < 128 { units += 1 }
      else if byte >= 192 { units += byte >= 240 ? 8 : 4 }
    }
    return (units + 3) / 4
  }

  private typealias Object = [String: Any]
  private static let rowLimit = 1 << 20
  private static let tailLimit = 8 << 20

  // Resolve both paths as in HistoricUsage. Open each session component
  // without following links, including if a directory changed after resolution.
  private static func file(_ path: String) -> FileHandle? {
    guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
    let home = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap {
      $0.isEmpty ? nil : URL(fileURLWithPath: $0)
    } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    let root = home.resolvingSymlinksInPath().path
    let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
    guard url.pathExtension == "jsonl", url.path.utf8.starts(with: (root + "/").utf8) else { return nil }
    let parts = url.path.utf8.dropFirst(root.utf8.count + 1).split(separator: 47)
      .map { String(decoding: $0, as: UTF8.self) }
    guard parts.count >= 2, let first = parts.first, ["sessions", "archived_sessions"].contains(first),
      !parts.contains(".."), let name = parts.last else { return nil }
    let flags = O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW
    var dir = open(root, flags | O_DIRECTORY)
    guard dir >= 0 else { return nil }
    defer { close(dir) }
    for part in parts.dropLast() {
      let next = openat(dir, part, flags | O_DIRECTORY)
      guard next >= 0 else { return nil }
      close(dir)
      dir = next
    }
    let fd = openat(dir, name, flags)
    guard fd >= 0 else { return nil }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
      info.st_nlink == 1 else { return nil }
    return handle
  }

  private static func sessionTail(path: String, threadID: String, limit: Int)
    -> (meta: Object, tail: Data, clipped: Bool)? {
    guard !Task.isCancelled, !threadID.isEmpty, let handle = file(path) else { return nil }
    defer { try? handle.close() }
    do {
      let length = try handle.seekToEnd()
      try handle.seek(toOffset: 0)
      guard let head = try handle.read(upToCount: min(Int(length), rowLimit)),
        let line = head.split(separator: 10, maxSplits: 1, omittingEmptySubsequences: false).first,
        let header = try JSONSerialization.jsonObject(with: line) as? Object,
        header["type"] as? String == "session_meta", let meta = header["payload"] as? Object,
        let id = meta["id"] as? String, id.utf8.elementsEqual(threadID.utf8)
      else { return nil }
      // A fixed EOF bounds reads even if the active rollout keeps growing.
      let start = min(length, UInt64(line.count + 1))
      let count = min(limit, Int(length - start))
      let clipped = count < length - start
      let tail: Data
      if head.count == length {
        tail = head.suffix(count)
      } else {
        try Task.checkCancellation()
        try handle.seek(toOffset: length - UInt64(count))
        guard let data = try handle.read(upToCount: count), data.count == count else { return nil }
        tail = data
      }
      return (meta, tail, clipped)
    } catch { return nil }
  }

  struct Automation: Equatable, Sendable {
    let title: String
    let schedule: String?
  }

  // The marker holds an ID only. Read a snapshot from a matching structured
  // tool receipt, never from prose or a claimed status in the marker.
  static func automation(path: String, threadID: String, id: String) -> Automation? {
    guard !id.isEmpty, id.utf8.count <= 160,
      let (_, tail, clipped) = sessionTail(path: path, threadID: threadID, limit: 2 << 20) else { return nil }
    let key = Data(id.utf8), newline = Data([10])
    var end = tail.endIndex
    for _ in 0..<32 {
      guard !Task.isCancelled,
        let hit = tail.range(of: key, options: .backwards, in: tail.startIndex..<end) else { break }
      let split = tail.range(of: newline, options: .backwards, in: tail.startIndex..<hit.lowerBound)
      if split == nil && clipped { break }
      let stop = tail.range(of: newline, in: hit.upperBound..<end)?.lowerBound ?? end
      let start = split?.upperBound ?? tail.startIndex
      end = split?.lowerBound ?? tail.startIndex
      guard stop - start <= rowLimit,
        let row = try? JSONSerialization.jsonObject(with: tail[start..<stop]) as? Object,
        row["type"] as? String == "response_item", let payload = row["payload"] as? Object,
        ["custom_tool_call_output", "function_call_output"].contains(payload["type"] as? String ?? "")
      else { continue }
      let texts = (payload["output"] as? [Object])?.compactMap { $0["text"] as? String }
        ?? [payload["output"] as? String ?? ""]
      for text in texts where text.contains(id) {
        guard let envelope = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object,
          let result = envelope["structuredContent"] as? Object, result["success"] as? Bool == true,
          result["automation_id"] as? String == id, let task = result["automation"] as? Object,
          task["id"] as? String == id, let title = label(task["title"]) else { continue }
        var schedule = label(task["display_schedule"])
        if schedule == nil, let rule = task["schedule"] as? String,
          rule.split(whereSeparator: \.isNewline).contains("RRULE:FREQ=HOURLY") {
          schedule = "每小时"
        }
        return Automation(title: title, schedule: schedule)
      }
    }
    return nil
  }

  private static func label(_ value: Any?) -> String? {
    guard let string = value as? String, string.utf8.count <= 512 else { return nil }
    let text = string.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    else { return nil }
    return text
  }

  static func read(path: String, threadID: String) -> ContextRecords? {
    guard let (meta, tail, clipped) = sessionTail(path: path, threadID: threadID, limit: tailLimit)
    else { return nil }
    do {
      var scan = Scan()
      let base = (meta["base_instructions"] as? Object)?["text"] as? String ?? meta["base_instructions"] as? String
      scan.add(.system, size(base))
      scan.add(.tools, size(meta["dynamic_tools"] ?? meta["tools"]))
      scan.result.partial = clipped
      // Walk backwards to stop at the newest replacement. A clipped first
      // line can be the suffix of a tool response, never parse it as a row.
      var end = tail.endIndex, linesLeft = 32_768
      let newline = Data([10])
      while end > tail.startIndex {
        try Task.checkCancellation()
        guard linesLeft > 0 else { scan.result.partial = true; break }
        linesLeft -= 1
        let split = tail.range(of: newline, options: .backwards, in: tail.startIndex..<end)
        if split == nil && clipped { break }
        let line = tail[(split?.upperBound ?? tail.startIndex)..<end]
        end = split?.lowerBound ?? tail.startIndex
        guard !line.isEmpty else { continue }
        // An oversized row might itself be a replacement history.
        guard line.count <= rowLimit else { scan.result.partial = true; break }
        #if canImport(ObjectiveC)
          autoreleasepool { scan.row(line) }
        #else
          scan.row(line)
        #endif
        if scan.result.compacted { break }
      }
      try Task.checkCancellation()
      scan.result.calls.reverse()
      return scan.result
    } catch { return nil }
  }

  private static func size(_ value: Any?) -> Int {
    if let text = value as? String { return estimate(text) }
    guard let value, !(value is NSNull), (value as? [Any])?.isEmpty != true,
      let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
    else { return 0 }
    return estimate(String(decoding: data, as: UTF8.self))
  }

  private struct Scan {
    var result = ContextRecords()
    var pending: [Data: Int] = [:]
    var sawUsage = false

    mutating func add(_ kind: Kind, _ amount: Int) {
      if amount > 0 { result.counts[kind, default: 0] += amount }
    }

    private func visibleSummary(_ text: String) -> Bool {
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      return !["", "context compacted", "context compacted.", "[encrypted]", "[redacted]", "[omitted]"]
        .contains(trimmed.lowercased())
    }

    mutating func row(_ bytes: Data) {
      guard let row = try? JSONSerialization.jsonObject(with: bytes) as? Object,
        let payload = row["payload"] as? Object else { result.partial = true; return }
      switch row["type"] as? String {
      case "response_item": item(payload)
      case "event_msg" where !sawUsage && payload["type"] as? String == "token_count":
        sawUsage = true
        guard let info = payload["info"] as? Object,
          let usage = info["last_token_usage"] as? Object else { return }
        for key in ["total_tokens", "input_tokens", "output_tokens", "cached_input_tokens", "reasoning_output_tokens"] {
          if let n = usage[key] as? NSNumber, "iIsSlLqQ".contains(String(cString: n.objCType)),
            let count = Int(exactly: n), count >= 0 { result.lastUsage[key] = count }
        }
      case "compacted":
        result.compacted = true
        let message = payload["message"] as? String ?? ""
        if let history = payload["replacement_history"] as? [Object] {
          for part in history.reversed() {
            if Task.isCancelled { return }
            item(part, summary: message)
          }
        } else if visibleSummary(message) {
          add(.summary, estimate(message))
        }
      default: break
      }
    }

    // Reverse traversal sees outputs before calls, including parallel tools
    // finishing out of order. Unpaired output remains in the category total.
    mutating func item(_ value: Object, summary: String? = nil) {
      guard let type = value["type"] as? String else { return }
      let key = ((value["call_id"] ?? value["id"]) as? String).map { Data($0.utf8) }
      switch type {
      case "message":
        let role = value["role"] as? String
        for text in texts(value["content"]) {
          switch role {
          case "system", "developer": add(.system, estimate(text))
          case "assistant": add(.assistant, estimate(text))
          case "user":
            let prefix = text.prefix(120).trimmingCharacters(in: .whitespacesAndNewlines)
            if summary != nil && (text == summary || prefix.hasPrefix("Another language model started to solve this problem")) {
              if visibleSummary(text) { add(.summary, estimate(text)) }
            } else if ["# AGENTS.md instructions", "<environment_context>", "<user_instructions>", "<INSTRUCTIONS>"]
              .contains(where: prefix.hasPrefix)
            {
              add(.instructions, estimate(text))
            } else { add(.user, estimate(text)) }
          default: break
          }
        }
      case "function_call_output", "custom_tool_call_output", "local_shell_call_output", "mcp_tool_call_output":
        let n = texts(value["output"]).reduce(0) { $0 + estimate($1) }
        add(.output, n)
        if let key, !key.isEmpty { pending[key, default: 0] += n }
      case "tool_search_output":
        add(.tools, size(value["tools"]))
      case "function_call", "custom_tool_call", "tool_search_call", "web_search_call", "local_shell_call", "mcp_tool_call":
        add(.assistant, size(value["arguments"] ?? value["input"] ?? value["action"]))
        let builtin = ["web_search_call", "local_shell_call", "tool_search_call"].contains(type)
        let name = value["name"] as? String ?? (builtin ? String(type.dropLast(5)) : "")
        let valid = !name.isEmpty && name.utf8.count <= 128 && name.utf8.allSatisfy {
          (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0)
        }
        let tokens = key.flatMap { pending.removeValue(forKey: $0) } ?? 0
        result.calls.append(Call(name: valid ? name : "未知工具", tokens: tokens))
      default: break // In particular, never estimate encrypted reasoning as text.
      }
    }

    private func texts(_ content: Any?) -> [String] {
      if let text = content as? String { return [text] }
      if let object = content as? Object, let text = object["text"] as? String { return [text] }
      let parts = (content as? Object)?["content"] ?? content
      return (parts as? [Object])?.compactMap { $0["text"] as? String } ?? []
    }
  }
}
