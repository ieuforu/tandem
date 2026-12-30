import SwiftUI
import WebKit

// Time actual card mounts, including the idle gate, WebKit and reveal.
// An unordered window can validate layout and page reuse, not display FPS.
@MainActor enum GenUILab {
  static func run(_ root: String) async throws {
    try await replay(root + "/cold", streaming: false)
    try await replay(root + "/warm", streaming: true)
    // Control for one-off startup costs of the process and cached bundle.
    try await replay(root + "/control", streaming: false)
  }

  private static func replay(_ root: String, streaming: Bool) async throws {
    let folder = URL(fileURLWithPath: root).appendingPathComponent("outputs")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let labels = ["过去七天", "可用空间"].map { $0 + " </script><b id=x>文本</b>" }
    let paths = try zip(["usage", "storage"], labels).map { name, title in
      let file = folder.appendingPathComponent(name + ".html")
      let data = WidgetWeb.genUIMarker + "\n" +
        #"{"title":"\#(title)","blocks":[{"type":"switch","label":"显示详情","value":false,"blocks":[{"type":"text","text":"明细"}]}]}"#
      try Data(data.utf8).write(to: file, options: .withoutOverwriting)
      return file.path
    }
    let markers = try paths.map { path in
      let json = try JSONEncoder().encode(["path": path])
      return ReplyWidget.prefix + String(decoding: json, as: UTF8.self) + "\u{e201}"
    }.joined(separator: "\n\n")
    let chat = Chat(.codex, Session(id: "lab-genui", title: "GenUI", cwd: root), root)
    chat.ready = true
    chat.historyReady = true
    chat.lines = (0..<120).map { Line(id: "t\($0)/a", kind: .agent, text: "历史消息 \($0)") }
      + [Line(id: "tail/cards", kind: .agent, text: markers)]
    let feed = FeedScroll(chat, saved: nil)
    let control = ReturnControl()
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 650),
      styleMask: .borderless, backing: .buffered, defer: true)
    window.contentView = feed
    defer {
      precondition(!NSApp.windows.contains(where: \.isVisible) && !window.isKeyWindow && !chat.rpc.connected)
      feed.detach()
      window.contentView = nil
      chat.close()
    }

    func pages(_ view: NSView) -> [WidgetWeb.Page] {
      if let page = view as? WidgetWeb.Page { return [page] }
      return view.subviews.flatMap { pages($0) }
    }
    func wait(_ action: String, until ready: () -> Bool) async throws {
      let deadline = ContinuousClock.now + .seconds(10)
      repeat {
        feed.layoutSubtreeIfNeeded()
        if ready() { return }
        try await Task.sleep(for: .milliseconds(12))
      } while ContinuousClock.now < deadline
      throw Issue("GenUI timeout: \(action)")
    }
    let files = Set(paths.map { Data($0.utf8) })
    func settled() -> Bool {
      let cards = pages(feed)
      return cards.count == files.count && Set(cards.compactMap { $0.identity?.path }) == files
        && cards.allSatisfy { page in
          page.source?.isGenUI == true && !page.configuration.websiteDataStore.isPersistent
            && page.measured > 44 && page.presented == page.measured && page.frame.height == page.measured
        } && abs(feed.maximum - feed.y) <= 0.5 && feed.reading == nil
    }
    var prewarmed: [WidgetWeb.Page] = []
    var frames: [WKFrameInfo] = []
    if streaming {
      let began = ScrollProbe.now()
      chat.activeTurn = "tail"
      chat.running = true
      feed.update(Timeline(chat: chat, pending: nil, arriving: nil, phase: .working,
        jump: 0, footer: 40, follow: .constant(true), returnControl: control)) { _ in }
      try await wait("blank prewarmed frames") {
        prewarmed = WidgetWeb.warmPages
        return prewarmed.count == files.count && prewarmed.allSatisfy { $0.readyFrame != nil }
      }
      precondition(pages(feed).isEmpty && prewarmed.allSatisfy {
        $0.identity == nil && $0.source == nil && $0.measured == 0 && !$0.configuration.websiteDataStore.isPersistent
      })
      print("GenUI two cards, blank runtime preparation ms", ScrollProbe.ms(began))
      frames = prewarmed.compactMap(\.readyFrame)
      chat.running = false
      chat.activeTurn = ""
    }
    let start = ScrollProbe.now()
    feed.update(Timeline(chat: chat, pending: nil, arriving: nil, phase: .done,
      jump: 0, footer: 40, follow: .constant(true), returnControl: control)) { _ in }
    try await wait("first measured") {
      let cards = pages(feed)
      return cards.count == files.count && cards.allSatisfy { $0.measured > 44 }
    }
    let measured = ScrollProbe.ms(start)
    try await wait("first layout", until: settled)
    print("GenUI two cards,", folder.deletingLastPathComponent().lastPathComponent, "measured ms", measured,
      "settled ms", ScrollProbe.ms(start))
    let originals = pages(feed)
    precondition(WidgetWeb.warmPages.isEmpty && prewarmed.allSatisfy { blank in
      originals.contains { $0 === blank && $0.readyFrame == nil && !$0.awaitingWarmLayout }
    })
    for (page, frame) in zip(prewarmed, frames) {
      let title = page.identity?.path == Data(paths[0].utf8) ? labels[0] : labels[1]
      let result: Any? = try await page.callAsyncJavaScript("""
        try { parent.document.body; return false; } catch {}
        return !document.getElementById("x") &&
          document.querySelector("h2")?.textContent === title;
        """, arguments: ["title": title], in: frame, contentWorld: .defaultClient)
      guard result as? Bool == true else { throw Issue("GenUI prewarmed sandbox or spec mismatch") }
    }
    let keys = originals.compactMap(\.identity)
    var returns = [Double]()
    for _ in 0..<3 {
      feed.contentView.scroll(to: .zero)
      feed.reflectScrolledClipView(feed.contentView)
      try await wait("park both cards") {
        pages(feed).isEmpty && keys.allSatisfy { WidgetWeb.hasPage($0) }
      }
      let began = ScrollProbe.now()
      guard feed.returnToLatest() else { throw Issue("GenUI missing return control") }
      try await wait("restore cards", until: settled)
      returns.append(ScrollProbe.ms(began))
      for (page, key) in zip(originals, keys) {
        guard pages(feed).contains(where: { $0 === page && $0.identity == key }) else {
          throw Issue("GenUI remounted a different page")
        }
      }
    }
    // These waits include asynchronous WebKit work and idle scheduling,
    // so a comparison against a single display frame would be misleading.
    print("GenUI two cards, warm return wall ms", returns)
    feed.verifyOffsets()
    print("PASS two offline GenUI cards, three round trips, page identity and tail position")
  }
}
