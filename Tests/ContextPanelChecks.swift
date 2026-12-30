import SwiftUI

@MainActor struct ContextPanelChecks {
  static func run(_ root: URL) async throws {
    typealias Usage = ContextReport.Usage
    let usage = Usage(used: 74, capacity: 101)
    precondition(usage.untilThreshold(75) == 2 && usage.untilThreshold(70) == 0)
    precondition(usage.untilThreshold(0) == nil && Usage().untilThreshold(75) == nil)
    precondition(Usage(used: 1, capacity: Int.max).untilThreshold(100) == Int.max - 1)
    var records = ContextRecords()
    records.counts = [.user: 7, .output: 36, .instructions: 14]
    records.calls = [.init(name: "a", tokens: 9), .init(name: "b", tokens: 8), .init(name: "a", tokens: 19)]
    let report = ContextReport(usage: usage, records: records)
    precondition(report.parts.last?.kind == nil && report.parts.last?.tokens == 17 && !report.scaled)
    precondition(report.tools.map(\.name) == ["a", "b"] && report.tools[0].calls == [9, 19])
    let scaled = ContextReport(usage: Usage(used: 31, capacity: 32), records: records)
    precondition(scaled.scaled && scaled.parts.reduce(0) { $0 + $1.tokens } == 31)
    precondition(scaled.tools.reduce(0) { $0 + $1.tokens } == scaled.parts.first { $0.kind == .output }?.tokens)
    let unknown = ContextReport(usage: Usage(), records: records)
    precondition(!unknown.scaled && unknown.parts.count == 3)
    let none = ContextReport(usage: Usage(used: 0, capacity: 100), records: records)
    precondition(none.parts.isEmpty && none.tools.allSatisfy { $0.tokens == 0 })
    print("PASS context threshold rounding, unknown and zero totals, capped estimates and tool shares")

    let chat = Chat(.codex, Session(id: "context", title: "离线测试", cwd: root.path), root.path)
    defer { chat.close() }
    chat.ready = true
    chat.attached = true
    chat.readSettings(["id": chat.sessionID, "model": "gpt-6.3-astra", "reasoningEffort": "max"])
    chat.rpc.read = { _, _ in preconditionFailure("local chart must not start a request") }
    chat.draft = "这条尚未发送"
    chat.usage(["tokenUsage": ["modelContextWindow": 100, "total": ["totalTokens": 4000],
      "last": ["totalTokens": 74, "inputTokens": 68, "outputTokens": 6, "cachedInputTokens": 42,
        "reasoningOutputTokens": 2]] as JSON])
    var tool = ToolActivity(kind: .shell, state: .done)
    tool.actions = [.read("sample")]
    var progress = ToolActivity(kind: .other, state: .active)
    progress.external = .mcp
    progress.title = "pending"
    chat.lines = [
      Line(kind: .user, text: String(repeating: "旧", count: 500)),
      Line(kind: .tool, text: "", label: "contextCompaction"),
      Line(kind: .user, text: "检查流程"),
      Line(kind: .tool, commandOutput: .complete, commandHeaderBytes: 5, text: "read\n12345678",
        label: "终端", activity: tool),
      Line(kind: .tool, text: "progress\nnot output", label: "MCP 工具", activity: progress),
      Line(kind: .agent, text: "已检查完毕")
    ]
    guard let sample = await ContextReport.read(chat) else { throw Issue("missing context summary") }
    precondition(sample.usage.used == 74 && sample.usage.cached == 42 && sample.usage.reasoning == 2)
    precondition(sample.partial && sample.compacted && sample.tools.map(\.tokens) == [2, 0])
    precondition(sample.parts.first { $0.kind == .user }?.tokens == 4)
    print("PASS only loaded rows after compaction, excluding drafts, status, cache and repeated tool headers")

    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 628, height: 608),
      styleMask: .borderless, backing: .buffered, defer: false)
    let host = NSHostingView(rootView: ContextPanel(chat: chat, close: {})
      .background(Color(nsColor: .windowBackgroundColor)))
    window.contentView = host
    defer { window.contentView = nil }
    for (scheme, filename) in [(NSAppearance.Name.darkAqua, "context-dark"), (.aqua, "context-light")] {
      window.appearance = NSAppearance(named: scheme)
      try await TaskFlowTest.layout(host)
      try TaskFlowTest.capture(host, to: root.appendingPathComponent(filename + ".png"))
    }
    precondition(!window.isVisible && chat.draft == "这条尚未发送" && chat.rpc.submitted.isEmpty)
    chat.invalidateLogin()
    let after = await ContextReport.read(chat)
    precondition(after == nil)
    print("PASS hidden light and dark context inspector, read-only display and logout")
  }
}
