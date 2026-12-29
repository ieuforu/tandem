import SwiftUI
import QuartzCore

// Never launch an agent, even if a command is invoked through accessibility.
@MainActor final class RPC {
  let shared = false
  var experimentalSearch = false
  let supportsIncludedThreadIDs = false
  var images = false
  let hasUnwrittenPrompt = false
  let connected = false
  var onEvent: ((String, JSON, Any?) -> Void)?
  var onUserMessage: ((String, JSON, WireUserMessage) -> Void)?
  var onLoss: ((String) -> Void)?
  func connect(_ engine: Engine, cwd: String) async throws { throw Issue("离线采样") }
  static func waitForExit(of thread: String) async throws {}
  func close() {}
  func withdrawQueuedPrompt() -> Bool { false }
  func send(_ payload: JSON) {}
  func call(_ method: String, timeout: Int, prepare: @escaping @Sendable () -> JSON,
    willSend: () throws -> Void, didWrite: (@MainActor @Sendable () -> Void)? = nil,
    withdrawablePrompt: Bool = false) async throws -> JSON {
    throw Issue("离线采样")
  }
  func call(_ method: String, _ params: JSON, timeout: Int = 45) async throws -> JSON {
    throw Issue("离线采样")
  }
}

// Observe events delivered to this window only. Let AppKit dispatch scrolling normally.
@MainActor private final class CheckWindow: NSWindow {
  var wheel: ((NSEvent) -> Void)?
  override func sendEvent(_ event: NSEvent) {
    if event.type == .scrollWheel && event.hasPreciseScrollingDeltas { wheel?(event) }
    super.sendEvent(event)
  }
}

@main @MainActor private final class DisplayCheck: NSObject, NSApplicationDelegate, NSWindowDelegate {
  private let test = CommandLine.arguments.contains("--self-test")
  private let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  private var window: CheckWindow!
  private var feed: FeedScroll?
  private var source: CADisplayLink?
  private var samples = ScrollSamples()
  private var display: CGDirectDisplayID = 0
  private var hz = 0
  private var interrupted = false
  private let start = NSButton(title: "开始采样", target: nil, action: nil)
  private let hint = NSTextField(labelWithString: "双指向上翻阅，快速滑动后松手，等惯性停止，再反向滚动。")
  private var deadline = 0.0
  private var remaining = 0

  static func main() {
    let app = NSApplication.shared
    let controller = DisplayCheck()
    app.delegate = controller
    app.setActivationPolicy(controller.test ? .prohibited : .regular)
    withExtendedLifetime(controller) { app.run() }
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    if test { alarm(20) }
    let menu = NSMenu(), item = NSMenuItem(), actions = NSMenu()
    actions.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    actions.addItem(withTitle: "退出采样", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    item.submenu = actions
    menu.addItem(item)
    NSApp.mainMenu = menu
    do { try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false) }
    catch { print("无法创建临时目录", error); exit(1) }
    let chat = Chat(.codex, Session(id: "display", title: "滚动测试 · 离线示例", cwd: work.path), work.path)
    chat.ready = true
    chat.opened = true
    chat.historyReady = true
    var rows = [Line]()
    for i in 1...360 {
      rows.append(Line(id: "q/\(i)", kind: .user, text: "第 \(i) 轮，检查消息滚动。"))
      rows.append(Line(id: "a/\(i)", kind: .agent, text: """
        ### 回放 \(i)
        这里有 **中文和英文**、行内 `Swift`、表格和代码。快速滑动后松手，观察自然减速。🙂

        | 项目 | 内容 |
        | --- | --- |
        | 当前轮次 | \(i) |
        | 场景 | 上翻、惯性与反向滚动 |

        ```swift
        let index = \(i)
        print(index)
        ```
        """))
    }
    chat.lines = rows
    let host = NSHostingView(rootView: Conversation(chat: chat, collapsed: false, meter: Meter()))
    let size = NSRect(x: 0, y: 0, width: 980, height: 650)
    window = CheckWindow(contentRect: size, styleMask: [.titled, .closable, .resizable],
      backing: .buffered, defer: false)
    window.title = "Tandem · 触控板与亮屏采样"
    window.delegate = self
    window.contentMinSize = NSSize(width: 760, height: 480)
    window.isReleasedWhenClosed = false
    let root = NSView(frame: size)
    window.contentView = root
    start.target = self
    start.action = #selector(begin)
    start.isEnabled = false
    for v: NSView in [host, start, hint] { v.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(v) }
    NSLayoutConstraint.activate([
      hint.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
      hint.centerYAnchor.constraint(equalTo: start.centerYAnchor),
      start.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
      start.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
      host.topAnchor.constraint(equalTo: start.bottomAnchor, constant: 10),
      host.leadingAnchor.constraint(equalTo: root.leadingAnchor),
      host.trailingAnchor.constraint(equalTo: root.trailingAnchor),
      host.bottomAnchor.constraint(equalTo: root.bottomAnchor)
    ])
    window.center()
    if test { window.alphaValue = 0; window.orderFront(nil) }
    else { window.makeKeyAndOrderFront(nil); NSApp.activate() }
    Task { @MainActor in
      for _ in 0..<200 {
        root.layoutSubtreeIfNeeded()
        if let f = self.findFeed(host), f.maximum > 5000, !f.visibleIDs.isEmpty {
          self.feed = f
          if self.test { self.selfTest(f); return }
          self.start.isEnabled = true
          return
        }
        try? await Task.sleep(for: .milliseconds(20))
      }
      print("无法加载测试会话")
      self.quit(1)
    }
  }

  private func findFeed(_ v: NSView) -> FeedScroll? {
    if let f = v as? FeedScroll { return f }
    for child in v.subviews { if let f = findFeed(child) { return f } }
    return nil
  }

  private var screenID: CGDirectDisplayID? {
    (window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
  }
  private var visible: Bool {
    window.isKeyWindow && window.occlusionState.contains(.visible) && window.isOnActiveSpace &&
      screenID == display && CGDisplayIsActive(display) != 0 && CGDisplayIsAsleep(display) == 0
  }
  @objc private func invalidateSample(_ note: Notification) { interrupted = true }
  @objc private func begin() {
    guard source == nil, let feed, let screen = window.screen, let id = screenID else { return }
    display = id
    hz = screen.maximumFramesPerSecond
    guard visible, hz > 0 else { hint.stringValue = "请点亮屏幕并保持窗口可见后重试。"; return }
    samples = ScrollSamples()
    interrupted = false
    for name in [NSWindow.didChangeScreenNotification, NSWindow.didChangeOcclusionStateNotification,
                 NSWindow.didResignKeyNotification] {
      NotificationCenter.default.addObserver(self, selector: #selector(invalidateSample(_:)), name: name, object: window)
    }
    NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(invalidateSample(_:)),
      name: NSWorkspace.screensDidSleepNotification, object: nil)
    window.wheel = { [weak self, weak feed] e in
      guard let self, let feed else { return }
      let clip = feed.contentView
      let pt = clip.convert(e.locationInWindow, from: nil)
      guard clip.bounds.contains(pt), pt.y > clip.bounds.minY + 52,
        pt.y < clip.bounds.maxY - feed.footer else { return }
      self.samples.wheel(e.phase, e.momentumPhase, dy: e.scrollingDeltaY, at: CACurrentMediaTime())
    }
    let link = feed.displayLink(target: self, selector: #selector(tick(_:)))
    let target = Float(min(hz, 120))
    link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, target), maximum: target, preferred: target)
    source = link
    start.isEnabled = false
    deadline = CACurrentMediaTime() + 20
    remaining = 0
    link.add(to: .main, forMode: .common)
    Task { @MainActor in
      try? await Task.sleep(for: .seconds(20))
      self.finish()
    }
  }

  @objc private func tick(_ link: CADisplayLink) {
    let now = CACurrentMediaTime()
    let left = max(0, Int(ceil(deadline - now)))
    if remaining != left {
      remaining = left
      hint.stringValue = "余 \(left) 秒 · 在消息区快速上翻，松手等待停止，再反向滑动。"
    }
    samples.tick(now, budget: link.targetTimestamp - link.timestamp, y: feed?.y ?? 0)
  }

  private func finish() {
    source?.invalidate()
    source = nil
    window.wheel = nil
    for name in [NSWindow.didChangeScreenNotification, NSWindow.didChangeOcclusionStateNotification,
                 NSWindow.didResignKeyNotification] {
      NotificationCenter.default.removeObserver(self, name: name, object: window)
    }
    NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.screensDidSleepNotification, object: nil)
    var vm: Int32 = 0
    var n = MemoryLayout.size(ofValue: vm)
    let knownVM = sysctlbyname("kern.hv_vmm_present", &vm, &n, nil, 0) == 0 && vm != 0
    let report = samples.report(maxHz: hz, interrupted: interrupted || !visible,
      simulated: knownVM || ProcessInfo.processInfo.environment["CI"] == "true")
    print(report)
    hint.stringValue = "采样已结束，可重新采样或关闭窗口。"
    start.isEnabled = true
    let alert = NSAlert()
    alert.messageText = "Tandem · 20 秒采样结果"
    alert.informativeText = report
    alert.addButton(withTitle: "完成")
    alert.addButton(withTitle: "复制结果")
    if alert.runModal() == .alertSecondButtonReturn {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(report, forType: .string)
    }
  }

  private func selfTest(_ f: FeedScroll) {
    f.contentView.scroll(to: NSPoint(x: 0, y: f.maximum - 2000))
    f.reflectScrolledClipView(f.contentView)
    precondition(f.reading != nil && !f.visibleIDs.isEmpty)
    f.contentView.scroll(to: NSPoint(x: 0, y: f.maximum))
    f.reflectScrolledClipView(f.contentView)
    precondition(f.reading == nil && abs(f.y - f.maximum) < 1)
    let empty = samples.report(maxHz: 60, interrupted: true, simulated: true)
    precondition(empty.contains("无效") && empty.contains("不足") && empty.contains("虚拟"))
    var mock = ScrollSamples()
    for i in 0...120 {
      let t = Double(i) / 120
      mock.wheel(i < 30 ? .changed : [], i == 30 ? .began : i > 30 ? .changed : [],
        dy: i < 12 ? 1 : -1, at: t)
      mock.tick(t, budget: 1.0 / 120, y: CGFloat(i))
    }
    mock.wheel([], .ended, dy: 0, at: 1.01)
    precondition(mock.gaps.count == 120 && mock.late == 0 && mock.reversals == 1 &&
      mock.momentum == 91 && mock.flings == 1 && mock.endings == 1)
    let output = mock.report(maxHz: 120, interrupted: false, simulated: true)
    precondition(output.contains("虚拟") && output.contains("8.33") && !output.contains("不足"))
    print("PASS offline Conversation and FeedScroll, synthetic sampling math only. LIVE UNVERIFIED")
    quit(0)
  }

  private func quit(_ status: Int32) {
    source?.invalidate()
    try? FileManager.default.removeItem(at: work)
    exit(status)
  }
  func windowWillClose(_ notification: Notification) { quit(0) }
  func applicationWillTerminate(_ notification: Notification) {
    try? FileManager.default.removeItem(at: work)
  }
}
