import Foundation

@main struct Settings {
  @MainActor static func main() async throws {
    let c = Chat(.codex, nil, FileManager.default.currentDirectoryPath)
    try await c.rpc.connect(.codex, cwd: c.cwd)
    defer { c.close() }
    let rows = try await c.rpc.call("thread/list", ["limit": 30]).rows("data")
    var seen = Set<String>()
    for row in rows {
      let level = row.str("reasoningEffort")
      if !seen.insert(level).inserted { continue }
      let t = try await c.rpc.call(
        "thread/read", ["threadId": row.str("id"), "includeTurns": false]
      ).obj("thread")
      c.readSettings(t)
      precondition(
        c.effort == t.str("reasoningEffort") && c.selected == t.str("model")
          && c.overrides().isEmpty)
      print("read", c.selected, c.effortLabel)
    }
    c.readSettings([:])
    precondition(c.effort.isEmpty && c.overrides().isEmpty)
    c.setEffort("high")
    c.readSettings(["reasoningEffort": "low"])
    precondition(c.overrides().str("effort") == "high" && c.overrides()["model"] == nil)
    print("override OK")
  }
}
