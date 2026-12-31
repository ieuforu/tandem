import Foundation

struct ContextRecordChecks {
  static func run() throws {
    typealias Object = [String: Any]
    let fm = FileManager.default
    let home = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CODEX_HOME"] ?? "")
      .resolvingSymlinksInPath()
    let temporary = [fm.temporaryDirectory, URL(fileURLWithPath: "/tmp")]
    guard temporary.contains(where: { home.path.hasPrefix($0.resolvingSymlinksInPath().path + "/") })
    else { throw CocoaError(.fileReadNoPermission) }
    let id = UUID().uuidString
    let folder = home.appendingPathComponent("sessions/" + id)
    let archive = home.appendingPathComponent("archived_sessions/" + id)
    let file = folder.appendingPathComponent("rollout-" + id + ".jsonl")
    let archived = archive.appendingPathComponent(file.lastPathComponent)
    let outside = home.appendingPathComponent(file.lastPathComponent)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { for url in [folder, archive, outside] { try? fm.removeItem(at: url) } }
    try fm.createDirectory(at: archive, withIntermediateDirectories: true)
    var data = Data()
    func emit(_ type: String, _ payload: Object) throws {
      data.append(try JSONSerialization.data(withJSONObject: ["type": type, "payload": payload]))
      data.append(10)
    }
    func message(_ role: String, _ text: String) -> Object {
      ["type": "message", "role": role, "content": [["type": "input_text", "text": text]]]
    }
    func read(_ url: URL) -> ContextRecords? { ContextRecords.read(path: url.path, threadID: id) }
    func check() throws -> ContextRecords {
      try data.write(to: file)
      guard let result = read(file) else { throw CocoaError(.fileReadCorruptFile) }
      return result
    }
    let estimate = ContextRecords.estimate
    precondition(estimate("") == 0 && estimate("abcd") == 1 && estimate("项目") == 2)
    try emit("session_meta", ["id": id, "base_instructions": ["text": "base"],
      "dynamic_tools": [["name": "tool"]]])
    let header = data
    let task: Object = ["id": "Automation_test", "title": "交接任务", "schedule": "BEGIN:VEVENT\nRRULE:FREQ=HOURLY\nEND:VEVENT"]
    let receipt: Object = ["success": true, "automation_id": "Automation_test", "automation": task]
    let encoded = try JSONSerialization.data(withJSONObject: ["structuredContent": receipt])
    let output: Object = ["type": "input_text", "text": String(decoding: encoded, as: UTF8.self)]
    try emit("response_item", ["type": "message", "role": "user", "output": [output]])
    try data.write(to: file)
    func automation(_ thread: String) -> ContextRecords.Automation? {
      ContextRecords.automation(path: file.path, threadID: thread, id: "Automation_test")
    }
    precondition(automation(id) == nil)
    try emit("response_item", ["type": "custom_tool_call_output", "output": [output]])
    try emit("response_item", message("assistant", "Automation_test"))
    try data.write(to: file)
    precondition(automation(id) == .init(title: "交接任务", schedule: "每小时"))
    precondition(automation("different") == nil)
    precondition(ContextRecords.automation(path: file.path, threadID: id, id: "Automation_other") == nil)
    data = header
    let project = "# AGENTS.md instructions for /tmp"
    let env = "<environment_context>test</environment_context>"
    for (role, text) in [("developer", "dev"), ("user", project), ("user", env),
      ("user", "hello"), ("assistant", "done")] {
      try emit("response_item", message(role, text))
    }
    try emit("event_msg", ["type": "user_message", "message": "hello"])
    try emit("response_item", ["type": "reasoning", "encrypted_content": "opaque"])
    try emit("response_item", ["type": "function_call", "call_id": "a", "name": "exec_command", "arguments": "cmd"])
    try emit("response_item", ["type": "custom_tool_call", "call_id": "b", "name": "apply_patch", "input": "patch"])
    try emit("response_item", ["type": "custom_tool_call_output", "call_id": "b",
      "output": [["type": "input_text", "text": "ok"], ["type": "input_image", "image_url": "opaque"]]])
    try emit("response_item", ["type": "function_call_output", "call_id": "a", "output": "abcdefgh"])
    try emit("response_item", ["type": "function_call", "call_id": "c", "name": "bad\nname"])
    try emit("event_msg", ["type": "token_count", "info": ["last_token_usage": ["input_tokens": 99]]])
    let usage: Object = ["total_tokens": 77, "output_tokens": 20, "input_tokens": -1,
      "reasoning_output_tokens": true, "cached_input_tokens": 0, "other": 8]
    try emit("event_msg", ["type": "token_count", "info": ["last_token_usage": usage]])
    var result = try check()
    precondition(result.counts[.instructions] == estimate(project) + estimate(env))
    precondition(result.counts[.system] == 2 && result.counts[.tools] != nil)
    precondition(result.counts[.user] == 2 && result.counts[.assistant] == 4)
    precondition(result.calls.map(\.name) == ["exec_command", "apply_patch", "未知工具"])
    precondition(result.calls.map(\.tokens) == [2, 1, 0] && result.counts[.output] == 3)
    precondition(!result.compacted && !result.partial)
    precondition(result.lastUsage == ["total_tokens": 77, "output_tokens": 20, "cached_input_tokens": 0])
    let replacement: [Object] = [message("user", "kept"), message("user", "summary"),
      ["type": "function_call", "name": "read", "call_id": "a"]]
    try emit("compacted", ["message": "summary", "replacement_history": replacement])
    try emit("response_item", ["type": "function_call_output", "call_id": "a", "output": "new"])
    data.removeLast() // complete JSON at EOF without a newline
    result = try check()
    precondition(result.compacted && !result.partial && result.lastUsage.isEmpty)
    precondition(result.counts[.user] == 1 && result.counts[.summary] == estimate("summary"))
    precondition(result.counts[.system] == 1 && result.counts[.instructions] == nil)
    precondition(result.calls.map(\.tokens) == [1] && result.calls.first?.name == "read")
    data.append(10)
    try emit("compacted", ["message": "", "replacement_history": [
      ["type": "compaction", "encrypted_content": "opaque"]]])
    try emit("event_msg", ["type": "token_count", "info": ["last_token_usage": ["total_tokens": 12]]])
    result = try check()
    precondition(result.compacted && result.calls.isEmpty && result.counts[.summary] == nil)
    precondition(result.lastUsage == ["total_tokens": 12])
    try emit("compacted", ["message": "[encrypted]"])
    result = try check()
    precondition(result.compacted && result.counts[.summary] == nil)
    try emit("compacted", ["message": "plain"])
    data.append(Data("{".utf8))
    result = try check()
    precondition(result.partial && result.counts[.summary] == estimate("plain"))
    data = header
    try emit("response_item", message("assistant", "old"))
    try emit("compacted", ["message": String(repeating: "x", count: 1 << 20)])
    try emit("response_item", message("user", "tail"))
    result = try check()
    precondition(result.partial && result.counts[.assistant] == nil && result.counts[.user] == 1)
    data = header
    data.append(Data(repeating: 65, count: 9 << 20))
    data.append(10)
    try emit("response_item", message("user", "tail"))
    result = try check()
    precondition(result.partial && result.counts[.user] == 1)
    precondition(ContextRecords.read(path: file.path, threadID: "other") == nil)
    try fm.moveItem(at: file, to: archived)
    precondition(read(archived)?.counts[.user] == 1)
    try fm.moveItem(at: archived, to: outside)
    try fm.createSymbolicLink(at: file, withDestinationURL: outside)
    precondition(read(outside) == nil && read(file) == nil)
    print("PASS isolated context categories, parallel calls, compaction, usage, limits and path checks")
  }
}
