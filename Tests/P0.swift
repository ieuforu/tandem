import SwiftUI

@main struct TestP0 {
  @MainActor static func main() async throws {
    _ = NSApplication.shared
    signal(SIGPIPE, SIG_IGN)
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let m = Model()
    m.storage = dir.appendingPathComponent("test.plist")
    let a = Chat(.codex, nil, "/tmp")
    let b = Chat(.agy, nil, "/tmp")
    a.opened = true
    b.opened = true
    a.draft = "尚未发送"
    a.photos = [Attachment(data: Data([1, 2, 3]))]
    m.register(a)
    m.register(b)
    m.focus(a)
    a.running = true
    m.focus(b)
    b.running = true
    precondition(a.running && b.running && !a.ended)
    a.finish()
    precondition(m.alerts[a.id] == "已完成")
    b.running = false
    m.leave()
    precondition(m.save())
    let n = Model()
    n.storage = m.storage
    n.restore()
    precondition(
      n.tabs.count == 2 && n.tabs.first?.draft == a.draft
        && n.tabs.first?.photos.first?.data == a.photos.first?.data)
    precondition(a.sandbox == "read-only")
    a.mode = .workspace
    precondition(a.sandbox == "workspace-write")
    a.sessionID = "demo"
    a.event(
      "thread/tokenUsage/updated",
      [
        "threadId": "demo",
        "tokenUsage": [
          "last": ["totalTokens": 40], "total": ["totalTokens": 120], "modelContextWindow": 200,
        ] as JSON,
      ], nil)
    precondition(a.contextUsed == 40 && a.contextMax == 200 && a.tokenTotal == 120)
    print("PASS workspace, alerts, draft, images, token event")
    await m.meter.refresh()
    if let w = m.meter.week {
      print(w.input, w.cached, w.output, w.total, w.sessions.count, w.skipped)
      for d in w.days.keys.sorted() { print(d.formatted(.dateTime.month().day()), w.days[d]!) }
      precondition(w.days.values.reduce(0, +) == w.total)
    }
    for limit in m.meter.limits { print(limit.label, limit.used, limit.reset?.description ?? "") }
  }
}
