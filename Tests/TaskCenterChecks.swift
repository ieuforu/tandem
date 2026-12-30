import SwiftUI

#if LIVE
  @testable import TandemCore
#endif

@MainActor enum TaskCenterChecks {
  // AppKit discards window-level mouse events while a window is unordered.
  // Hit-test each real SwiftUI label and deliver just its normal button action.
  private struct TestStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
      configuration.label.overlay(Probe(press: configuration.trigger))
    }
    struct Probe: NSViewRepresentable {
      final class Hit: NSView {
        var press: (() -> Void)?
        override func mouseDown(with event: NSEvent) { press?() }
      }
      let press: () -> Void
      func makeNSView(context: Context) -> Hit { Hit() }
      func updateNSView(_ view: Hit, context: Context) { view.press = press }
    }
  }

  static func run() async throws {
    let model = Model(), store = RecentStore()
    let root = FileManager.default.temporaryDirectory
    model.storage = root.appendingPathComponent(UUID().uuidString + ".plist")
    func tab(_ title: String) -> Chat {
      let row = Session(id: UUID().uuidString, title: title, cwd: root.path)
      let c = Chat(.codex, row, root.path)
      c.rpc.close()
      c.opened = true
      c.ready = true
      model.tabs.append(c)
      return c
    }
    let current = tab("当前会话"), question = tab("确认本次导出的时间范围")
    let approval = tab("核对项目权限"), running = tab("整理本周开发进展"), done = tab("更新变更记录")
    current.draft = "未发送的草稿"
    model.chat = current
    store.start(model, network: false)
    defer {
      store.stop()
      model.pendingSave?.cancel()
      model.tabs.forEach { $0.close() }
    }
    store.rows = [RecentEntry(Session(id: "remote", title: "旧请求", cwd: root.path), status: "waitingOnApproval")]
    let original = store.rows
    precondition(store.taskGroups().isEmpty && store.pendingTaskCount == 0)
    for c in [question, approval, running, done] { c.running = true }
    let form = QuestionForm(["questions": [["id": "q", "question": "选择时间范围"]]])!
    question.requests = [Consent(key: "q", title: "范围", detail: "", no: [:], form: form)]
    approval.requests = [Consent(key: "a", title: "审批", detail: "授权", yes: [:], no: [:])]
    done.activeTurn = "turn"
    done.event("turn/completed", ["threadId": done.sessionID,
      "turn": ["id": "turn", "status": "completed", "durationMs": 62000]], nil)
    store.unread = [question.sessionID, done.sessionID]
    store.dismissNotices(store.notices)
    let groups = store.taskGroups()
    guard store.pendingTaskCount == 2, groups[.waiting]?.first?.questions == 1,
      groups[.waiting]?.last?.approvals == 1, groups[.running]?.map(\.id) == [running.id],
      let receipt = groups[.finished]?.first, receipt.finish?.seconds == 62, receipt.unread
    else { throw Issue("Task grouping or timing") }
    precondition(TaskCenter.relative(.distantPast, now: .distantPast.addingTimeInterval(185)) == "3 分钟前")
    done.running = true
    done.finish("启动失败")
    guard let failed = store.taskGroups()[.finished]?.first?.finish,
      failed.result.status == "failed", let seconds = failed.seconds, seconds < 62
    else { throw Issue("A failed startup reused the previous turn's duration") }
    store.dismissNotices(store.notices)

    var opened = false
    let host = NSHostingView(rootView: TaskCenter(store: store) { opened = true }.buttonStyle(TestStyle()))
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
      styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    defer { window.contentView = nil }
    func layout() async throws {
      for _ in 0..<5 {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(15))
      }
      precondition(!window.isVisible && !window.isKeyWindow)
    }
    func clickFirstRow(x: CGFloat) throws {
      let point = NSPoint(x: x, y: host.bounds.height - 95)
      guard let hit = host.hitTest(point) as? TestStyle.Probe.Hit,
        let event = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
      else { throw Issue("Missing task button") }
      hit.mouseDown(with: event)
    }
    try await layout()
    try clickFirstRow(x: 308)
    try await layout()
    guard store.taskGroups()[.waiting]?.first?.muted == true, !opened, model.chat === current,
      store.pendingTaskCount == 2, store.unread.contains(question.sessionID)
    else { throw Issue("Task mute changed selection or lost a request") }
    try clickFirstRow(x: 120)
    try await layout()
    guard opened, model.chat === question, question.requests.first?.form === form, form.active,
      approval.requests.count == 1, store.unread == [done.sessionID], current.draft == "未发送的草稿"
    else { throw Issue("Task row routed incorrectly or changed other conversations") }
    question.finish()
    guard let muted = store.taskGroups()[.finished]?.first, muted.id == question.id, muted.muted,
      !store.canNotify(question.id), store.notices.isEmpty, store.canNotify(done.id)
    else { throw Issue("Muted completion leaked or was discarded") }
    store.toggleTaskMute(muted)
    question.running = true
    question.finish("模拟失败")
    precondition(store.notices.map(\.chatID) == [question.id] && store.canNotify(question.id))
    precondition(store.taskGroups()[.finished]?.count == 2)
    store.toggleTaskMute(store.taskGroups()[.finished]!.first!)
    precondition(store.notices.isEmpty)
    let extras = (0..<21).map { tab("会话 \($0)") }
    store.observe(model.tabs)
    for c in extras { c.running = true; c.finish() }
    precondition(store.taskGroups()[.finished]?.count == 20)
    precondition(store.taskGroups()[.muted]?.map(\.id) == [question.id])
    precondition(store.rows == original)
    model.previousLoginTabs = Set(model.tabs.map(\.id))
    store.accountDidChange.send()
    precondition(store.taskGroups().isEmpty && store.notices.isEmpty && store.pendingTaskCount == 0)
    precondition(!store.openTask(receipt) && !store.canNotify(done.id))
    print("PASS task center click, timing, mute, unread, de-duplication and login isolation")
  }
}
