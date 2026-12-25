import SwiftUI

@main struct MarkdownTest {
  @MainActor static func main() async throws {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    let dir = URL(fileURLWithPath: CommandLine.arguments[1])
    let source = """
      ## 标题
      你好，**世界** [链接](https://example.org)
      > 引用
      - [x] 任务完成

      | 表头 | 数字 |
      | :--- | ---: |
      | `a|b` | 42 |
      """
    func waitForWorker() async throws {
      for _ in 0..<1000 {
        if !RichReply.workerBusy { return }
        try await Task.sleep(for: .milliseconds(2))
      }
      preconditionFailure("preparation stalled")
    }
    let heavy = (1...90).map { "第 \($0) 行 **测试**" }.joined(separator: "\n")
    RichReply.prefetch([heavy, "旧的请求"])
    RichReply.prefetch([])
    RichReply.prefetch([source, source])
    try await waitForWorker()
    precondition(!RichReply.warmed(heavy, inline: "第 1 行 **测试**"))
    precondition(!RichReply.warmed("旧的请求", inline: "旧的请求"))
    for key in ["标题", "你好，**世界** [链接](https://example.org)", "引用", "任务完成", "`a|b`", "42"] {
      precondition(RichReply.warmed(source, inline: key))
      precondition(RichReply.parsedInline(key) == ReplyMarkdown.inline(key))
    }
    let start = CACurrentMediaTime()
    for _ in 0..<1000 { RichReply.prefetch([source, source]) }
    print("1000 warm requests ms", (CACurrentMediaTime() - start) * 1000)
    precondition(!RichReply.workerBusy)
    let text = source + "\n\n```swift\nlet result = 42\n```\n\n完成"
    RichReply.prefetch([String(repeating: "a", count: 17000), text])
    try await waitForWorker()
    let host = NSHostingView(rootView: RichReply(text: text)
      .padding(20).frame(width: 520).background(.white).environment(\.colorScheme, .light))
    host.setFrameSize(host.fittingSize)
    let window = NSWindow(contentRect: host.bounds, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    window.alphaValue = 0
    window.orderFront(nil)
    try await Task.sleep(for: .milliseconds(100))
    host.layoutSubtreeIfNeeded()
    precondition(host.bounds.height > 200)
    let image = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: image)
    try image.representation(using: .png, properties: [:])!.write(
      to: dir.appendingPathComponent("markdown.png"))
    print("PASS background prefetch, cancellation, cache reuse and Markdown layout")
  }
}
