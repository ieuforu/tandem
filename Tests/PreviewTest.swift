import SwiftUI

// Render the same Desk and native text views as the app, using synthetic data only.
@main struct PreviewTest {
  @MainActor static func main() async throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let model = Model()
    model.storage = root.appendingPathComponent("fixture.plist")
    let titles = ["整理本周的开发进展", "导出项目的更新记录", "检查同步逻辑", "配置新的工作区", "优化列表滚动", "整理快捷键"]
    let rows = titles.enumerated().map { i, title in
      Session(id: "fixture-\(i)", title: title, cwd: root.appendingPathComponent("Tandem").path,
        updated: Date().addingTimeInterval(-Double(i * i * 3600 + 60)))
    }
    model.snapshots[.codex] = Snapshot(info: "fixture", canList: true, sessions: rows)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 780),
      styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.titlebarSeparatorStyle = .none
    window.appearance = NSAppearance(named: .aqua)
    let host = NSHostingView(rootView: Desk(model: model))
    window.contentView = host
    window.makeKeyAndOrderFront(nil)
    func capture(_ name: String) async throws {
      try await Task.sleep(for: .milliseconds(450))
      host.layoutSubtreeIfNeeded()
      host.displayIfNeeded()
      let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
      host.cacheDisplay(in: host.bounds, to: rep)
      let data = rep.representation(using: .png, properties: [:])!
      try data.write(to: root.appendingPathComponent("\(name).png"))
      print("Rendered", name, host.bounds.size)
    }
    try await capture("home")
    let chat = Chat(.codex, rows[0], rows[0].cwd)
    chat.ready = true
    chat.opened = true
    chat.selected = "Codex"
    chat.effort = "high"
    chat.lines = [
      Line(id: "u", kind: .user, text: "整理一下这周的进展，再给我一个复测命令。"),
      Line(id: "a", kind: .agent, text: """
        ## 本周进展
        完成了 **会话恢复** 和 **流式渲染** 的改进。切换会话后，草稿和阅读位置都会保留。

        | 模块 | 验收重点 |
        | --- | --- |
        | 会话列表 | 搜索和切换 |
        | 消息区 | 滚动和选区 |

        在项目根目录运行下面的命令，可以复测回到最新消息的表现。
        ```bash
        bash Tests/motion.sh --returns
        ```
        """)
    ]
    model.register(chat)
    model.chat = chat
    try await capture("chat")
    window.appearance = NSAppearance(named: .darkAqua)
    try await capture("dark")
    window.setContentSize(NSSize(width: 780, height: 636))
    chat.running = true
    chat.activeTurn = "t"
    chat.lines.append(Line(id: "t/live", kind: .agent, text: "正在检查最新的滚动测试结果。"))
    try await capture("compact")
    precondition(chat.lines.count == 3 && model.chat === chat)
    window.setContentSize(NSSize(width: 1024, height: 670))
    window.appearance = NSAppearance(named: .aqua)
    chat.running = false
    chat.activeTurn = ""
    chat.lines = [
      Line(id: "u2", kind: .user, text: "用 Swift 统计一下这周的任务进度。"),
      Line(id: "a2", kind: .agent, text: """
        用 `filter` 筛出已完成的任务，再统计总数。

        ```swift
        struct TaskItem {
            let title: String
            let done: Bool
        }

        let tasks = [
            TaskItem(title: "检查会话切换", done: true),
            TaskItem(title: "检查滚动位置", done: false)
        ]
        let completed = tasks.filter { $0.done }
        print(completed.count, "/", tasks.count)
        ```

        这组数据的输出是 **1 / 2**。
        """)
    ]
    try await capture("code")
  }
}
