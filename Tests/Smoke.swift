import Foundation

@main struct Smoke {
  @MainActor static func main() async {
    signal(SIGPIPE, SIG_IGN)
    let engine: Engine = CommandLine.arguments.contains("agy") ? .agy : .codex
    let dir = FileManager.default.currentDirectoryPath
    let chat = Chat(engine, nil, dir)
    await chat.open()
    print(engine, "ready", chat.ready, "models", chat.choices.count, chat.error.prefix(160))
    guard chat.ready else {
      chat.close()
      exit(2)
    }
    var deltas = 0
    let fn = chat.rpc.onEvent
    chat.rpc.onEvent = { m, p, id in
      if m == "item/agentMessage/delta"
        || p.obj("update").str("sessionUpdate") == "agent_message_chunk"
      {
        deltas += 1
      }
      if engine == .codex && !m.contains("tokenUsage") {
        print(
          m, String(p.str("threadId").prefix(6)), String(chat.sessionID.prefix(6)),
          p.obj("item").str("type"), p.obj("error").str("message").prefix(100))
      }
      fn?(m, p, id)
    }
    if engine == .codex {
      print(chat.choices.map(\.id))
      chat.selected = chat.choices.first(where: { $0.id == "gpt-5.4-mini" })?.id ?? ""
    }
    chat.draft = "Tandem client connectivity check. No tools. Reply with exactly TANDEM_OK."
    chat.submit()
    for _ in 0..<600 where chat.running {
      if !chat.requests.isEmpty { chat.stop() }
      try? await Task.sleep(for: .milliseconds(100))
    }
    print(
      "complete", !chat.running, "stream events", deltas, "lines", chat.lines.count, "ok",
      chat.lines.last?.text.contains("TANDEM_OK") == true, chat.error.prefix(200))
    let sid = chat.sessionID
    chat.close()
    guard !sid.isEmpty, !chat.running, chat.lines.last?.kind == .agent else { exit(3) }
    try? await Task.sleep(for: .seconds(1))
    let other = Chat(engine, Session(id: sid, title: "Test", cwd: dir), dir)
    await other.open()
    print(
      "reopened", other.ready, other.lines.count,
      other.lines.last?.text.contains("TANDEM_OK") == true, other.error.prefix(120))
    guard other.ready, other.lines.last?.kind == .agent else {
      other.close()
      exit(4)
    }
    other.draft = "No tools. Repeat only the exact response you gave in the previous turn."
    other.submit()
    for _ in 0..<450 where other.running {
      if !other.requests.isEmpty { other.stop() }
      try? await Task.sleep(for: .milliseconds(100))
    }
    print(
      "continued", !other.running, other.lines.count,
      other.lines.last?.text.contains("TANDEM_OK") == true, other.error.prefix(180))
    other.close()
  }
}
