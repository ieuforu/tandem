import SwiftUI
import WebKit

@MainActor enum WidgetChecks {
  // Capture the sandbox's frame on resize without exposing a handler to page scripts.
  @MainActor private final class FrameProbe: NSObject, WKScriptMessageHandler {
    let receiver = WidgetWeb.Receiver()
    var frame: WKFrameInfo?
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
      if !message.frameInfo.isMainFrame { frame = message.frameInfo }
      receiver.userContentController(controller, didReceive: message)
    }
  }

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
    let automation = ReplyGenUI.prefix + #"{"display_automation":{"automation_id":"Automation_abc123"}}"# + ReplyGenUI.suffix
    precondition(ReplyGenUI(automation, streaming: false) == .automation("Automation_abc123"))
    for count in 1..<automation.count {
      precondition(ReplyGenUI(String(automation.prefix(count)), streaming: true) == .pending)
    }
    precondition(ReplyGenUI(String(automation.dropLast()), streaming: false) == .invalid)
    precondition(ReplyGenUI(automation.replacingOccurrences(of: "abc123", with: "../../"), streaming: false) == .invalid)
    precondition(ReplyGenUI(ReplyGenUI.prefix + #"{"unknown":{}}"# + ReplyGenUI.suffix, streaming: false) == .unsupported)
    precondition(ReplyGenUI("示例 " + automation, streaming: false) == nil)
    precondition(ReplyGenUI(automation + " 示例", streaming: false) == nil)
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
        addEventListener("message", ({data}) => {
          if (!input.parentElement.hidden && input.value === "a@example.org" &&
              window.openai.widgetState.privateContent.ok && [800, 801, 184].includes(data))
            document.getElementById("probe").style.height = data + "px";
        });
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
    func containsPayload(_ view: NSView) -> Bool {
      if let text = view as? NSTextView, text.string.contains("display_automation") { return true }
      return view.subviews.contains { containsPayload($0) }
    }
    host.rootView = RichReply(text: automation, project: project, columnWidth: 340, chat: chat)
    try await TaskFlowTest.layout(host)
    precondition(containsPayload(host))
    for streaming in [true, false] {
      host.rootView = reply("已设置。\n\n" + (streaming ? String(automation.dropLast()) : automation), streaming: streaming)
      try await TaskFlowTest.layout(host)
      precondition(page(host) == nil && !containsPayload(host))
    }
    try TaskFlowTest.capture(host, to: root.appendingPathComponent("native-automation.png"))
    print("PASS native automation, streaming boundaries, fallback and preview isolation")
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
    guard let original = web as? WidgetWeb.Page, let key = original.identity,
      WidgetWeb.reservedHeight(key, width: 340) == 173, !original.hasOverflow else { throw Issue("丢失预览高度") }
    precondition(WidgetWeb.hasPage(key) && WidgetWeb.reservedHeight(key, width: 512) == nil)
    func show(_ id: String = "first", width: CGFloat = 340) async throws -> WidgetWeb.Page {
      var text = reply("预览\n\n" + reference)
      text.columnWidth = width
      if id != "first" { text.widgetRow = id }
      host.rootView = text
      for _ in 0..<200 {
        host.layoutSubtreeIfNeeded()
        if let found = page(host) as? WidgetWeb.Page, found.measured > 0,
          found.measuredWidth == width, found.frame.height == found.measured { return found }
        try await Task.sleep(for: .milliseconds(25))
      }
      throw Issue("无法显示离线预览")
    }
    func hide() async throws {
      host.rootView = reply("普通回复")
      try await TaskFlowTest.layout(host) { page(host) == nil }
    }
    let restored = try await show()
    precondition(restored === original)
    // The sandboxed frame resizes only if the form, selected tab and private
    // JS state survived. Parent never reads the form.
    for height in [801, 800, 184] {
      _ = try await restored.evaluateJavaScript("window.frames[0].postMessage(\(height),'*')")
      try await TaskFlowTest.layout(host) {
        restored.hasOverflow == (height > 800) && restored.frame.height == CGFloat(min(height, 800))
      }
    }
    try await hide()
    precondition(WidgetWeb.reservedHeight(key, width: 340) == 184)
    let narrower = try await show(width: 300)
    precondition(narrower === original && narrower.measured == 184)
    try await hide()
    precondition(WidgetWeb.reservedHeight(key, width: 300) == 184)
    precondition(WidgetWeb.reservedHeight(key, width: 340) == nil)
    let separate = try await show("different-row")
    precondition(separate !== original)
    try await hide()
    guard let separateKey = separate.identity,
      let separateHeight = WidgetWeb.reservedHeight(separateKey, width: 340) else { throw Issue("缺少预览高度") }
    let legacy = Data("<div style='height:151px'>Changed</div>".utf8)
    try legacy.write(to: file)
    let changed = try await show()
    precondition(changed !== original && changed.measured == 151)
    precondition(WidgetWeb.reservedHeight(key, width: 340) == nil)
    try await hide()
    let other = try await show("third-row")
    try await hide()
    guard let otherKey = other.identity else { throw Issue("缺少预览标识") }
    precondition(!WidgetWeb.hasPage(separateKey) && separate.identity == nil && separate.source == nil)
    precondition(WidgetWeb.reservedHeight(separateKey, width: 340) == separateHeight)
    precondition(WidgetWeb.reservedHeight(key, width: 340) == 151)
    // An evicted row can reserve its old dimensions during the read, but the
    // changed file must invalidate the hint before the new page is displayed.
    let reloaded = try await show("different-row")
    precondition(reloaded !== separate && reloaded.measured == 151)
    precondition(WidgetWeb.reservedHeight(separateKey, width: 340) == nil)
    try await hide()
    WidgetWeb.discard(separateKey)
    WidgetWeb.discard(key)
    WidgetWeb.discard(otherKey)
    precondition(WidgetWeb.reservedHeight(key, width: 340) == nil && !window.isVisible && chat.rpc.submitted.isEmpty)

    let detail = "更多详情 </script><b id=unexpected>样例</b>"
    let spec = """
      <!--tandem-genui:v1-->
      {"title":"演示","blocks":[{"type":"switch","label":"显示详情","value":false,
        "blocks":[{"type":"text","text":"\(detail)"}]}]}
      """
    try Data(spec.utf8).write(to: file)
    let genUI = try await show("genui")
    try await hide()
    let probe = FrameProbe()
    probe.receiver.page = genUI
    let controller = genUI.configuration.userContentController
    controller.removeScriptMessageHandler(forName: "size", contentWorld: .defaultClient)
    controller.add(probe, contentWorld: .defaultClient, name: "size")
    let resized = try await show("genui", width: 300)
    guard resized === genUI, let genKey = genUI.identity, let frame = probe.frame,
      !genUI.configuration.websiteDataStore.isPersistent else { throw Issue("未找到 GenUI 离线预览子帧") }
    let collapsed = genUI.measured
    let result: Any? = try await genUI.callAsyncJavaScript("""
      try { parent.document.body; return "未隔离"; } catch {}
      const toggle = document.querySelector('[role=switch]');
      if (toggle?.getAttribute('aria-checked') !== 'false' ||
          !document.body.innerText.includes('显示详情') || document.body.innerText.includes('更多详情'))
        return "初始状态错误";
      toggle.click();
      for (let i = 0; i < 40; i++) {
        if (toggle.getAttribute('aria-checked') === 'true' && document.body.innerText.includes(detail) &&
            !document.getElementById('unexpected')) return "ok";
        await new Promise(resolve => setTimeout(resolve, 25));
      }
      return "开关未展开或文本被解析为 HTML";
      """, arguments: ["detail": detail], in: frame, contentWorld: .defaultClient)
    guard result as? String == "ok" else { throw Issue("GenUI 交互失败，\(String(describing: result))") }
    try await TaskFlowTest.layout(host) { genUI.measured > collapsed && genUI.frame.height == genUI.measured }
    try await hide()
    WidgetWeb.discard(genKey)
    precondition(!window.isVisible && chat.draft == "草稿" && chat.rpc.submitted.isEmpty)
    print("PASS offline GenUI switch, literal markup, frame isolation and height change")

    // Project markers have no automatic HTML permission. Both data-only
    // cards should still appear, while the third (scripted) file stays closed.
    let output = root.appendingPathComponent("outputs")
    try fm.createDirectory(at: output, withIntermediateDirectories: true)
    let firstCard = output.appendingPathComponent("usage.html")
    let second = output.appendingPathComponent("estimate.html")
    let manual = output.appendingPathComponent("plain.html")
    try Data(spec.utf8).write(to: firstCard)
    try Data(spec.replacingOccurrences(of: "演示", with: "估算").utf8).write(to: second)
    try Data(fragment.utf8).write(to: manual)
    let rejected = try ProjectReader.widget(at: manual.path, requiringPrefix: WidgetWeb.genUIMarker)
    precondition(rejected == nil)
    let markers = [firstCard, second, manual].map {
      ReplyWidget.prefix + "{\"path\":\"\($0.path)\"}\u{e201}"
    }.joined(separator: "\n\n")
    func inlinePages(_ view: NSView) -> [WidgetWeb.Page] {
      if let item = view as? WidgetWeb.Page { return [item] }
      return view.subviews.flatMap { inlinePages($0) }
    }
    host.rootView = reply(markers)
    for _ in 0..<200 {
      host.layoutSubtreeIfNeeded()
      if inlinePages(host).filter({ $0.measured > 0 }).count >= 2 { break }
      try await Task.sleep(for: .milliseconds(25))
    }
    let cards = inlinePages(host)
    guard cards.count == 2, cards.allSatisfy({ $0.measured > 0 && $0.source?.isGenUI == true }),
      Set(cards.compactMap { $0.identity?.path }) == Set([Data(firstCard.path.utf8), Data(second.path.utf8)])
    else { throw Issue("项目卡片自动展开或普通 HTML 确认异常") }
    try await hide()
    for card in cards { if let id = card.identity { WidgetWeb.discard(id) } }
    print("PASS two project GenUI cards open automatically, legacy HTML stays closed")

    try legacy.write(to: file)
    // Deliver a native pixel-wheel event over the wide WebView. The
    // horizontal scroller between it and the timeline must not eat the delta.
    chat.ready = true
    chat.opened = true
    chat.historyReady = true
    chat.lines = (0..<40).map { Line(id: "t\($0)/a", kind: .agent, text: "前文 \($0)") }
      + [Line(id: "t/preview", kind: .agent, text: reference)]
    // Load both cards in a single pinned reply just as a completed turn does.
    do {
      let launch = root.appendingPathComponent("outputs/launch.html")
      let estimate = root.appendingPathComponent("outputs/size.html")
      for (file, label, h) in [(launch, "发布后", 12), (estimate, "视频时长", 5)] {
        let lines = Array(repeating: "演示文字", count: h).joined(separator: "\\n")
        let data = WidgetWeb.genUIMarker + "\n" +
          #"{"title":"\#(label)","blocks":[{"type":"text","text":"\#(lines)"}]}"#
        try Data(data.utf8).write(to: file)
      }
      let text = [launch, estimate].map {
        ReplyWidget.prefix + "{\"path\":\"\($0.path)\"}\u{e201}"
      }.joined(separator: "\n\n第二张卡片\n\n")
      let legacyLine = chat.lines.removeLast()
      chat.lines.append(Line(id: "end/cards", kind: .agent, text: text))
      let sample = FeedScroll(chat, saved: nil)
      window.contentView = sample
      defer { sample.detach(); chat.lines[chat.lines.count - 1] = legacyLine }
      sample.update(Timeline(chat: chat, pending: nil, arriving: nil, phase: .done,
        jump: 0, footer: 40, follow: .constant(true))) { _ in }
      var samples: [Int] = []
      var counted = 0
      for _ in 0..<380 {
        sample.layoutSubtreeIfNeeded()
        let value = Int(sample.maximum.rounded())
        if samples.last != value { samples.append(value); counted = 0 }
        let current = inlinePages(sample)
        if current.count == 2, current.allSatisfy({
          $0.measured > 100 && $0.frame.height == $0.measured && $0.presented == $0.measured
        }) {
          counted += 1
          if counted >= 8 { break }
        }
        try await Task.sleep(for: .milliseconds(8))
      }
      guard counted >= 8, samples == samples.sorted(), abs(sample.y - sample.maximum) < 1,
        !window.isVisible else { throw Issue("双卡展开时底部回跳或未稳定，\(samples)") }
      print("PASS pinned two-card reveal", samples)
    }
    let feed = FeedScroll(chat, saved: nil)
    window.contentView = feed
    defer { feed.detach() }
    feed.update(Timeline(chat: chat, pending: nil, arriving: nil, phase: .done,
      jump: 0, footer: 40, follow: .constant(true))) { _ in }
    // Wait for the reveal and the host's next intrinsic-height pass before
    // measuring a delta relative to the settled bottom.
    var stable = 0, last: CGFloat = -1
    for _ in 0..<200 {
      feed.layoutSubtreeIfNeeded()
      if page(feed)?.frame.height == 151 && feed.maximum > 100 && abs(feed.maximum - feed.y) < 1,
        last == feed.maximum { stable += 1 } else { stable = 0 }
      if stable >= 10 { break }
      last = feed.maximum
      try await Task.sleep(for: .milliseconds(25))
    }
    guard stable >= 10, let width = page(feed)?.frame.width, width >= feed.contentView.bounds.width - 49
    else { throw Issue("预览宽度或底部定位异常，预览 \(String(describing: page(feed)?.frame))，视口 \(feed.contentView.bounds)") }
    guard let preview = page(feed) as? WidgetWeb.Page,
      let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
        wheel1: 32, wheel2: 0, wheel3: 0) else { throw Issue("缺少消息内预览") }
    cg.timestamp = DispatchTime.now().uptimeNanoseconds
    cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
    guard let event = NSEvent(cgEvent: cg) else { throw Issue("无法生成滚动事件") }
    preview.scrollWheel(with: event)
    // Check delivery before the next idle prefetch can change estimates.
    for _ in 0..<100 {
      feed.layoutSubtreeIfNeeded()
      if abs(feed.maximum - feed.y - 32) < 1 { break }
      try await Task.sleep(for: .milliseconds(2))
    }
    precondition(abs(feed.maximum - feed.y - 32) < 1)
    precondition(!window.isVisible && chat.draft == "草稿" && chat.rpc.submitted.isEmpty)
    print("PASS inline widget width", width, "viewport", feed.contentView.bounds.width,
      "wheel offset", feed.maximum - feed.y, "pt, isolated forms, tabs, remount, resize, file replacement, eviction and width-aware height hints")
  }
}
