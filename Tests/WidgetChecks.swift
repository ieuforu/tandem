import SwiftUI
import WebKit

@MainActor enum WidgetChecks {
  static func run(_ root: URL) async throws {
    let home = ProcessInfo.processInfo.environment["CODEX_HOME"]!
    let project = root.path
    let session = "local-example"
    let folder = URL(fileURLWithPath: home).appendingPathComponent("visualizations/2026/12/30/" + session)
    let file = folder.appendingPathComponent("design.html")
    let fm = FileManager.default
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    func marker(_ path: String) -> String {
      ReplyWidget.prefix + "{\"path\":\"\(path)\",\"title\":\"设计方案\",\"mode\":\"wide\"}\u{e201}"
    }
    func parse(_ line: String) -> ReplyWidget? {
      ReplyWidget(line, session: session, project: project)
    }
    let reference = marker(file.path)
    precondition(parse(reference)?.automatic == true && parse(reference)?.wide == true)
    precondition(parse(marker(project + "/work/example.html"))?.automatic == false)
    precondition(parse(marker(project + "/outputs/demo/a.html"))?.automatic == false)
    for path in [project + "/work/../example.html", project + "-other/outputs/demo.html",
      project + "/work/.other/file.html", project + "/work/page.txt", "https://example.org/a.html",
      home + "/visualizations/2026/12/30/another/design.html", home + "/sessions/example.html"]
    {
      precondition(parse(marker(path)) == nil)
    }
    for bad in ["> " + reference, "    " + reference, reference + "!", String(reference.dropLast())] {
      precondition(parse(bad) == nil)
    }
    let alias = folder.appendingPathComponent("link.html")
    try Data(repeating: 65, count: (1 << 20) + 1).write(to: file)
    precondition((try? ProjectReader.widget(at: file.path)) == nil)
    try Data("OK".utf8).write(to: file)
    try fm.createSymbolicLink(at: alias, withDestinationURL: file)
    precondition((try? ProjectReader.widget(at: alias.path)) == nil)
    try fm.removeItem(at: alias)
    try fm.linkItem(at: file, to: alias)
    precondition((try? ProjectReader.widget(at: file.path)) == nil)
    try fm.removeItem(at: alias)
    print("PASS scoped widget paths, incomplete markers, hard links, symlinks and oversized sources")

    // A local interaction changes the measured height only if tab selection,
    // form validation, state, and frame isolation all work in the actual page.
    let fragment = """
      <div id="probe" style="height:90px">
        <div class="nav nav-pills" role="tablist">
          <button role="tab" class="nav-link" aria-controls="one">One</button>
          <button role="tab" class="nav-link" aria-controls="two" id="switch">Two</button>
        </div>
        <div role="tabpanel" id="one">Initial</div>
        <div role="tabpanel" id="two" hidden><input required type="email"></div>
      </div>
      <script>
      document.addEventListener('DOMContentLoaded', async () => {
        try { parent.document.body; return; } catch {}
        if (window.webkit?.messageHandlers?.size || window.RTCPeerConnection) return;
        document.getElementById('switch').click();
        const input = document.querySelector('input');
        input.value = 'x';
        if (input.checkValidity() || input.parentElement.hidden) return;
        input.value = 'a@example.org';
        await window.openai.setWidgetState({privateContent:{ok:input.checkValidity()}});
        if (window.openai.widgetState.privateContent.ok)
          setTimeout(() => document.getElementById('probe').style.height = '173px', 120);
      });
      </script>
      """
    try Data(fragment.utf8).write(to: file)
    let chat = Chat(.codex, Session(id: session, title: "测试", cwd: project), project)
    chat.draft = "草稿"
    func reply(_ input: String, streaming: Bool = false) -> RichReply {
      let line = Chat.line(["id":"a", "type":"agentMessage", "text":input], turn:"t")!
      return RichReply(text: line.text, project: project, streaming: streaming, columnWidth: 340, chat: chat, allowsWidgets: true)
    }
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 440),
      styleMask: .borderless, backing: .buffered, defer: false)
    let host = NSHostingView(rootView: reply("~~~\n" + reference + "\n~~~"))
    window.contentView = host
    defer { window.contentView = nil; chat.close() }
    func page(_ node: NSView) -> WKWebView? {
      if let web = node as? WKWebView { return web }
      for view in node.subviews { if let web = page(view) { return web } }
      return nil
    }
    try await TaskFlowTest.layout(host)
    precondition(page(host) == nil)
    host.rootView = RichReply(text: reference, project: project, columnWidth: 340, chat: chat)
    try await TaskFlowTest.layout(host)
    precondition(page(host) == nil)
    host.rootView = reply(reference, streaming: true)
    try await TaskFlowTest.layout(host)
    precondition(page(host) == nil)
    host.rootView = reply("预览\n\n" + reference)
    for _ in 0..<200 {
      host.layoutSubtreeIfNeeded()
      if page(host)?.frame.height == 173 { break }
      try await Task.sleep(for: .milliseconds(25))
    }
    guard let web = page(host), web.frame.height == 173, !web.configuration.websiteDataStore.isPersistent,
      web.url?.absoluteString == "about:blank", chat.draft == "草稿", chat.rpc.submitted.isEmpty
    else { throw Issue("交互预览未能在消息中完成离线操作") }
    host.rootView = reply("普通回复")
    try await TaskFlowTest.layout(host)
    precondition(page(host) == nil && !window.isVisible)
    print("PASS agentMessage → inline widget, fenced and streaming suppression, isolated form and tab actions, resize and teardown")
  }
}
