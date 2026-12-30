import SwiftUI
import QuartzCore

// Observe the view's native cadence separately from the model's throttled
// flush clock. A callback is not proof that the compositor presented a frame.
@MainActor private final class DisplayProbe: NSObject {
  private let window: NSWindow
  private let screen: NSScreen
  private let display: CGDirectDisplayID
  private var link: CADisplayLink?
  private var started: Double?
  private var firstCallback: Double?
  private var invalid = false
  private var previous: Double?
  private var gaps = [Double](), budgets = [Double]()
  private var overBudget = 0, late = 0

  init?(_ window: NSWindow) {
    guard ProcessInfo.processInfo.environment["TANDEM_LIVE_MOTION"] == "1" else { return nil }
    guard let screen = window.screen ?? NSScreen.screens.first,
      let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
      CGDisplayIsActive(id.uint32Value) != 0, CGDisplayIsAsleep(id.uint32Value) == 0
    else {
      print("LIVE UNVERIFIED (no active, awake display)")
      return nil
    }
    self.window = window
    self.screen = screen
    display = id.uint32Value
    super.init()
  }

  private var visible: Bool {
    window.screen == screen && window.isVisible && window.alphaValue > 0 && !window.isMiniaturized
      && window.occlusionState.contains(.visible) && window.isOnActiveSpace
      && CGDisplayIsActive(display) != 0 && CGDisplayIsAsleep(display) == 0
  }
  @objc private func interrupted(_ note: Notification) { invalid = true }
  func start(_ view: NSView) {
    guard visible, !view.isHiddenOrHasHiddenAncestor else { invalid = true; return }
    for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didChangeScreenNotification] {
      NotificationCenter.default.addObserver(self, selector: #selector(interrupted(_:)), name: name, object: window)
    }
    NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(interrupted(_:)),
      name: NSWorkspace.screensDidSleepNotification, object: nil)
    gaps.reserveCapacity(360)
    budgets.reserveCapacity(360)
    link = view.displayLink(target: self, selector: #selector(tick(_:)))
    started = CACurrentMediaTime()
    link?.add(to: .main, forMode: .common)
  }
  @objc private func tick(_ sender: CADisplayLink) {
    let now = CACurrentMediaTime()
    if firstCallback == nil, let started { firstCallback = (now - started) * 1000 }
    let budget = sender.targetTimestamp - sender.timestamp
    guard budget > 0, window.occlusionState.contains(.visible) else { invalid = true; return }
    if let previous, let priorBudget = budgets.last {
      let gap = (now - previous) * 1000
      gaps.append(gap)
      if gap > priorBudget * 1.5 { overBudget += 1 }
    }
    if now > sender.targetTimestamp { late += 1 }
    budgets.append(budget * 1000)
    previous = now
  }
  func stop() {
    link?.invalidate()
    link = nil
    NotificationCenter.default.removeObserver(self)
    NSWorkspace.shared.notificationCenter.removeObserver(self)
  }
  func report() {
    stop()
    guard !invalid, visible, gaps.count >= 10, let firstCallback else {
      print("LIVE UNVERIFIED (display unavailable, visibility changed or too few callbacks)", budgets.count)
      return
    }
    print("LIVE display-link callbacks", budgets.count, "first callback ms", firstCallback, "past target", late,
      "gaps >1.5x prior budget", overBudget, "(callback timing only, not presented FPS)")
    MotionTest.report("LIVE callback interval", gaps)
    MotionTest.report("LIVE target interval", budgets)
  }
}

// Sample on the main thread, intersect intervals only after the replay.
// Timeline submissions take priority over the enclosing AppKit calls.
@MainActor private final class WaitTrace {
  enum Phase: String, CaseIterable {
    case scroll, prefetch, measurement, content, viewport, otherSubmit
    case move, layout, display, checks, windowConstraints, windowLayout, windowDisplay, windowUpdate
    case flush, awaitingUpdate
  }
  var spans = [(Phase, Range<UInt64>)]()
  var waits = [Range<UInt64>]()

  func submit(_ work: TimelineWork, _ span: Range<UInt64>) {
    let phase: Phase = switch work {
    case .scroll: .scroll
    case .prefetch: .prefetch
    case .measurement: .measurement
    case .content: .content
    case .viewport: .viewport
    default: .otherSubmit
    }
    spans.append((phase, span))
  }

  func report(returnInterval: Range<UInt64>? = nil) {
    let work = Dictionary(grouping: spans, by: { $0.0 }).mapValues { RangeSet($0.map { $0.1 }) }
    func length(_ set: RangeSet<UInt64>) -> UInt64 {
      set.ranges.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
    }
    func describe(_ label: String, _ intervals: RangeSet<UInt64>) {
      func ms(_ ns: UInt64) -> String { String(format: "%.3f", Double(ns) / 1e6) }
      var remaining = intervals
      var fields = [String]()
      for phase in Phase.allCases {
        guard let ranges = work[phase] else { continue }
        let covered = remaining.intersection(ranges)
        if covered.isEmpty { continue }
        fields.append("\(phase.rawValue)=\(ms(length(covered)))")
        remaining.subtract(covered)
      }
      print("wait overlap", label, "ms", ms(length(intervals)), fields.joined(separator: " "),
        "unattributed=" + ms(length(remaining)))
    }
    if let returnInterval { describe("return", RangeSet([returnInterval])) }
    // Multiple queued callbacks may have waited on exactly the same work.
    let long = waits.filter { $0.count > 8_340_000 }
    describe(">8.34ms union (\(long.count) samples)", RangeSet(long))
    for (index, wait) in waits.enumerated().sorted(by: { $0.element.count > $1.element.count }).prefix(5) {
      describe("#\(index)", RangeSet(wait))
    }
  }
}

// AppKit can also flush a window after the explicit scroll operation ends.
// Record actual calls only. Other run loop work stays unattributed.
private final class ProbeWindow: NSWindow {
  weak var trace: WaitTrace?
  override func updateConstraintsIfNeeded() {
    let start = ScrollProbe.now()
    super.updateConstraintsIfNeeded()
    trace?.spans.append((.windowConstraints, start..<ScrollProbe.now()))
  }
  override func layoutIfNeeded() {
    let start = ScrollProbe.now()
    super.layoutIfNeeded()
    trace?.spans.append((.windowLayout, start..<ScrollProbe.now()))
  }
  override func displayIfNeeded() {
    let start = ScrollProbe.now()
    super.displayIfNeeded()
    trace?.spans.append((.windowDisplay, start..<ScrollProbe.now()))
  }
  override func update() {
    let start = ScrollProbe.now()
    super.update()
    trace?.spans.append((.windowUpdate, start..<ScrollProbe.now()))
  }
}

// A production pipe reader and AppKit run loop with independent clocks. The
// measurements cover application work and scheduling, not display refresh.
@main struct MotionTest {
  @MainActor static func main() {
    alarm(30)  // Also bound a blocked main thread or pipe writer.
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    Task { @MainActor in
      do {
        try await run()
        // Allow sample to finish symbolication with a live process. Do not
        // extend the measured interval or hold onto the window and chat.
        if CommandLine.arguments.contains("--sample") { try await Task.sleep(for: .seconds(5)) }
        exit(0)
      }
      catch { print("FAIL", error.localizedDescription); exit(1) }
    }
    app.run()
  }

  static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
  static func ms(_ end: UInt64, _ start: UInt64) -> Double {
    (Double(end) - Double(start)) / 1e6
  }
  static func reportMemory(_ stage: String) {
    guard CommandLine.arguments.contains("--memory") else { return }
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    guard result == KERN_SUCCESS else { return }
    print("memory", stage, "resident", info.resident_size, "peak", info.resident_size_peak,
      "footprint", info.phys_footprint)
  }
  static func report(_ label: String, _ samples: [Double]) {
    let sorted = samples.sorted()
    let values = [0.5, 0.95, 0.99, 1].map {
      String(format: "%.3f", sorted[Int(ceil(Double(sorted.count) * $0)) - 1])
    }
    print(label, "ms p50,p95,p99,max", values, ">16.67", samples.filter { $0 > 16.67 }.count)
  }

  // Keep the timer handler off MainActor. Only immutable timestamps and the
  // number of coalesced expirations cross to the queue being measured.
  static func startProbe(first: UInt64, period: UInt64, end: UInt64,
    sample: @escaping @MainActor @Sendable (UInt64, UInt64, Int) -> Void,
    finished: @escaping @MainActor @Sendable () -> Void) -> DispatchSourceTimer {
    let queue = DispatchQueue(label: "motion.probe", qos: .userInitiated)
    let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
    timer.setEventHandler {
      let fired = now(), ticks = Int(timer.data)
      guard fired < end else { timer.cancel(); return }
      DispatchQueue.main.async { sample(fired, now(), ticks) }
    }
    timer.setCancelHandler { DispatchQueue.main.async { finished() } }
    timer.schedule(deadline: DispatchTime(uptimeNanoseconds: first),
      repeating: .nanoseconds(Int(period)), leeway: .nanoseconds(0))
    timer.activate()
    return timer
  }

  @MainActor static func history(audit: Bool) -> [Line] {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 400, pixelsHigh: 280,
      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
      bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    NSColor.systemTeal.setFill()
    NSRect(x: 0, y: 0, width: 400, height: 280).fill()
    NSGraphicsContext.restoreGraphicsState()
    let picture = Attachment(data: bitmap.representation(using: .png, properties: [:])!)
    var rows = [Line]()
    for i in 0..<180 {
      rows.append(Line(id: "p\(i)/photo", kind: .user, text: "第 \(i) 轮，请检查图片。", photos: [picture]))
      rows.append(Line(id: "p\(i)/cmd", kind: .tool, text: "pwd", label: "终端"))
      let token = audit ? "编号_\(i)_" : ""
      let extra = audit ? String(repeating: "\n// \(token)", count: i % 5) : ""
      rows.append(Line(id: "p\(i)/reply", kind: .agent, text: """
        ### 第 \(i) 轮测试
        \(token)这段历史包含 **中文**、图片、代码块和表格。

        | 项目 | 编号 |
        | --- | ---: |
        | \(token)渲染 | \(i) |
        | 滚动 | \(i + 1) |

        ```swift
        let value = \(i)
        print(value)\(extra)
        ```
        """))
    }
    return rows
  }

  @MainActor static func run() async throws {
    let root = CommandLine.arguments[1]
    let chat = Chat(.codex, Session(id: "demo", title: "fixture", cwd: root), root)
    let seed = "正在回复。"
    chat.ready = true
    chat.opened = true
    chat.historyReady = true
    let audit = CommandLine.arguments.contains("--audit")
    chat.lines = history(audit: audit) + [Line(id: "t/live", kind: .agent, text: seed)]
    chat.running = true
    chat.activeTurn = "t"
    let host = NSHostingView(rootView: Conversation(chat: chat, collapsed: false, meter: Meter()))
    let window = ProbeWindow(contentRect: CGRect(x: 0, y: 0, width: 1050, height: 740),
      styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    let live = DisplayProbe(window)
    window.alphaValue = live == nil ? 0 : 1
    window.ignoresMouseEvents = true
    window.orderFront(nil)
    let pipe = Pipe(), output = pipe.fileHandleForWriting
    defer { live?.stop(); chat.close(); try? output.close(); window.orderOut(nil) }

    func find<T: NSView>(_ type: T.Type, in node: NSView) -> T? {
      if let match = node as? T { return match }
      for child in node.subviews { if let match = find(type, in: child) { return match } }
      return nil
    }
    func wait(_ label: String, until done: () -> Bool) async throws {
      let end = now() + 4_000_000_000
      while !done() {
        guard now() < end else { throw Issue("timeout: " + label) }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(10))
      }
    }
    try await wait("feed and composer") {
      find(FeedScroll.self, in: host)?.stamp == chat.revision && find(MessageView.self, in: host)?.send != nil
    }
    let f = find(FeedScroll.self, in: host)!
    let editor = find(MessageView.self, in: host)!
    @discardableResult func move(_ to: CGFloat) -> (moved: UInt64, laidOut: UInt64) {
      f.contentView.scroll(to: NSPoint(x: 0, y: to))
      f.reflectScrolledClipView(f.contentView)
      let moved = now()
      host.layoutSubtreeIfNeeded()
      let laidOut = now()
      host.displayIfNeeded()
      return (moved, laidOut)
    }
    precondition(f.maximum > 20_000)
    let discrete = CommandLine.arguments.contains("--pixel-wheel")
    let wheel = discrete || CommandLine.arguments.contains("--wheel")
    let actionsOnly = CommandLine.arguments.contains("--actions")
    if !wheel && !actionsOnly { move(f.maximum - 4_000) }
    try await Task.sleep(for: .milliseconds(350))
    precondition(window.makeFirstResponder(editor))
    reportMemory("before stream")
    editor.setMarkedText("周末", selectedRange: NSRange(location: 2, length: 0),
      replacementRange: NSRange(location: editor.string.utf16.count, length: 0))
    func checkInput() throws {
      guard window.firstResponder === editor, editor.hasMarkedText(), editor.string == "周末",
        editor.markedRange() == NSRange(location: 0, length: 2) else { throw Issue("lost composition") }
    }

    func clickToBottom() {
      let point = f.convert(NSPoint(x: f.bounds.midX, y: f.bounds.maxY - f.footer - 24), to: nil)
      for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        window.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
      }
    }

    if wheel || actionsOnly {
      func display() {
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
      }
      func checkOffset(_ expected: CGFloat) throws {
        try checkInput()
        guard abs(f.maximum - f.y - expected) < 1, (f.reading == nil) == (expected == 0),
          !f.visibleFrames.isEmpty else {
          throw Issue("expected \(expected) pt from bottom, got \(f.maximum - f.y)")
        }
      }
      func checkActionChanges() async throws {
        // Interrupt the button transitions before they finish. Only the
        // supplement row should reserve space, never a fading glyph or menu.
        guard window.makeFirstResponder(editor), let input = editor.enclosingScrollView else {
          throw Issue("missing composer after return")
        }
        let withActions = f.footer
        func replaceDraft(_ value: String) {
          editor.insertText(value, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        }
        replaceDraft("/")
        try await wait("hide supplement row") { f.footer < withActions }
        let compact = f.footer
        let frame = input.convert(input.bounds, to: host)
        for (running, draft) in [(false, "/"), (false, "/model "), (false, "/Users/me"), (true, "/")] {
          chat.running = running
          replaceDraft(draft)
          for _ in 0..<3 {
            try await Task.sleep(for: .milliseconds(16))
            display()
            guard window.firstResponder === editor, editor.enclosingScrollView === input,
              editor.string == draft, chat.draft == draft, input.convert(input.bounds, to: host) == frame,
              f.footer == compact, f.reading == nil, abs(f.maximum - f.y) < 1
            else { throw Issue("action change moved editor or lost follow for \(draft)") }
          }
        }
        replaceDraft("周末")
        try await wait("restore supplement row") { f.footer == withActions }
        print("PASS rapid command, send and stop changes preserve composer geometry, focus and follow")
      }
      display()
      try checkOffset(0)
      if actionsOnly {
        try checkInput()
        editor.unmarkText()
        editor.didChangeText()
        try await wait("committed draft") { chat.draft == "周末" }
        try await Task.sleep(for: .milliseconds(120))
        display()
        try await checkActionChanges()
        return
      }
      var synchronous = [Double](), next = [Double](), delivery = [Double]()
      // Ten short round trips, then stay up to exercise incoming text and the jump button.
      live?.start(f)
      for i in 0..<168 {
        let step = i % 16
        let delta: Int32 = step < 8 ? 32 : -32
        let distance = CGFloat(min(step + 1, 15 - step) * 32)
        let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
          wheel1: delta, wheel2: 0, wheel3: 0)!
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        // Keep the continuous gesture and independent precise deltas separate.
        // A windowless CGEvent has no system touch sequence to advance.
        cg.timestamp = DispatchTime.now().uptimeNanoseconds
        if !discrete { cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: i == 0 ? 1 : 2) }
        guard let event = NSEvent(cgEvent: cg), event.hasPreciseScrollingDeltas,
          event.scrollingDeltaY == CGFloat(delta) else { throw Issue("invalid wheel event") }
        let inputY = f.y
        let start = now()
        f.scrollWheel(with: event)
        let afterEvent = f.maximum - f.y
        display()
        synchronous.append(ms(now(), start))
        // A hosted window can defer its clip bounds change to the next
        // run-loop pass. Retain every delta and record delivery separately.
        let deadline = start + 200_000_000
        while abs(f.maximum - f.y - distance) >= 1 && now() < deadline {
          try await Task.sleep(for: .milliseconds(1))
          display()
        }
        delivery.append(ms(now(), start))
        if i < 2 || abs(f.maximum - f.y - distance) >= 1 {
          print("wheel step", i, "phase", event.phase.rawValue, "delta", event.scrollingDeltaY,
            "offset", afterEvent, f.maximum - f.y, "clip origin", inputY, f.y,
            "responsive", type(of: f).isCompatibleWithResponsiveScrolling)
        }
        try checkOffset(distance)
        // FeedScroll reports bottom changes asynchronously. Time the next
        // synchronous layout separately from time spent waiting in the queue.
        await withCheckedContinuation { resume in DispatchQueue.main.async { resume.resume() } }
        let after = now()
        display()
        next.append(ms(now(), after))
        try checkOffset(distance)
        try await Task.sleep(for: .milliseconds(8))
      }
      if !discrete {
        let end = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
          wheel1: 0, wheel2: 0, wheel3: 0)!
        end.timestamp = DispatchTime.now().uptimeNanoseconds
        end.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        end.setIntegerValueField(.scrollWheelEventScrollPhase, value: 4)
        f.scrollWheel(with: NSEvent(cgEvent: end)!)
      }
      live?.report()
      report("wheel through expected offset", delivery)
      print("wheel first step ms event + layout + display", synchronous[0], "next layout + display", next[0])
      report("wheel steady event + layout + display", Array(synchronous.dropFirst()))
      report("wheel steady next layout + display", Array(next.dropFirst()))
      func append(_ text: String) async throws {
        let height = f.visibleFrames["a/t/live/0"]?.height ?? 0
        chat.event("item/agentMessage/delta", ["threadId": "demo", "turnId": "t",
          "itemId": "live", "delta": text], nil)
        chat.flushText()
        try await wait("wheel delta layout") {
          f.stamp == chat.revision && (f.visibleFrames["a/t/live/0"]?.height ?? 0) > height + 10
        }
      }
      guard f.reading != nil else { throw Issue("wheel did not leave bottom") }
      // At 256 pt the reply itself is below the viewport. Bring it into
      // view for the line-height check while keeping follow disabled.
      move(f.maximum - 64)
      try await wait("visible live row") { f.visibleFrames["a/t/live/0"] != nil }
      guard let anchor = f.reading else { throw Issue("missing wheel anchor") }
      try await append("\n\n向上阅读时继续输出。")
      try checkInput()
      guard let held = f.reading, held.id == anchor.id, abs(held.offset - anchor.offset) < 1 else {
        throw Issue("delta moved reading anchor")
      }
      editor.unmarkText()
      editor.didChangeText()
      clickToBottom()
      try await wait("click to bottom") { f.reading == nil && abs(f.maximum - f.y) < 1 }
      try await append("\n\n回到底部后继续输出。")
      guard f.reading == nil, abs(f.maximum - f.y) < 1, !f.visibleFrames.isEmpty,
        chat.draft == "周末" else { throw Issue("lost follow or draft after click") }
      print("PASS 168", discrete ? "independent pixel" : "phased touch",
        "steps, 10 returns, Chinese composition, held anchor, click and follow")

      // A small reversal should not surrender the viewport to the next delta.
      move(f.maximum - 4)
      move(f.maximum - 3)
      guard let heldNearEnd = f.reading else { throw Issue("early follow on reversal") }
      try await append("\n\n轻轻回滚后继续阅读。")
      guard let afterDelta = f.reading, heldNearEnd.id == afterDelta.id,
        abs(heldNearEnd.offset - afterDelta.offset) < 1 else { throw Issue("reversal lost anchor") }
      // Simulate a hidden clip view moving without a transcript revision.
      let oldY = f.y
      f.isHidden = true
      f.contentView.setBoundsOrigin(NSPoint(x: 0, y: oldY - 120))
      f.reflectScrolledClipView(f.contentView)
      f.isHidden = false
      f.resumeDisplay()
      guard abs(f.y - oldY) < 1, f.reading?.id == afterDelta.id else {
        throw Issue("hidden bounds displaced reading position")
      }
      move(f.maximum)
      guard f.reading == nil else { throw Issue("scroll to edge failed to follow") }
      print("PASS near-edge reversal, live delta, hidden bounds and manual return")

      try await checkActionChanges()

      // Outside the timed replay, jump a short distance so the selected
      // source stays mounted. Removing the row would dismiss the pill itself.
      move(f.maximum - 32)
      guard let wrapper = f.superview as? FeedContainer, let control = f.boundReturnControl,
        let row = f.visibleHost("a/t/live/0"), let text = find(SelectionView.self, in: row),
        !text.string.isEmpty, window.makeFirstResponder(text)
      else { throw Issue("missing selectable live reply") }
      let range = NSRange(location: 0, length: 1)
      text.setSelectedRange(range)
      text.presentSelection()
      guard wrapper.accessory.bubble != nil, f.reading != nil, f.returnToLatest(),
        wrapper.accessory.bubble == nil, text.selectedRange() == range,
        window.firstResponder === text, text.window === window, chat.draft == "周末",
        f.reading == nil, abs(f.y - f.maximum) < 1
      else { throw Issue("direct return lost selection or retained its old quote pill") }

      if discrete {
        func scroll(momentum: Bool) {
          let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
            wheel1: 32, wheel2: 0, wheel3: 0)!
          cg.timestamp = DispatchTime.now().uptimeNanoseconds
          cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
          if momentum { cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 2) }
          let event = NSEvent(cgEvent: cg)!
          precondition(event.momentumPhase.isEmpty != momentum)
          f.scrollWheel(with: event)
          display()
        }
        scroll(momentum: true)
        guard f.reading == nil, abs(f.maximum - f.y) < 1 else { throw Issue("old momentum after jump") }
        scroll(momentum: false)
        try await wait("new input after jump") { abs(f.maximum - f.y - 32) < 1 && f.reading != nil }
        print("PASS post-jump inertia blocked, next direct pixel delta delivered")
      }

      move(f.maximum - 2400)
      chat.event("item/agentMessage/delta", ["threadId": "demo", "turnId": "t",
        "itemId": "live", "delta": "更多内容"], nil)
      chat.flushText()
      try await wait("deferred return indicator") {
        f.deferredThrough == chat.revision && control.scroll === f && control.pending
      }
      // Replace the feed before dismantling its predecessor. The new feed
      // has no deferred tail and won't emit a nil/non-nil transition.
      let replacement = FeedScroll(chat, saved: nil)
      replacement.isHidden = true
      replacement.update(Timeline(chat: chat, pending: nil, arriving: nil, phase: .working,
        jump: 0, footer: f.footer, follow: .constant(true), returnControl: control)) { _ in }
      guard !f.returnToLatest(), f.reading != nil, !replacement.returnToLatest() else {
        throw Issue("stale or hidden feed accepted direct return")
      }
      try await wait("replacement return indicator") { !control.pending }
      f.detach()
      guard control.scroll === replacement else { throw Issue("old feed detached new owner") }
      replacement.detach()
      guard control.scroll == nil else { throw Issue("detached feed retained its control") }
      print("PASS direct return clears quote pill, preserves selection and draft, and rejects stale owners")
      return
    }

    // Check all shared stable IDs before and after every move. A correction
    // to a measured height above the viewport can legitimately change f.y.
    var photos = Set<String>()
    var worstDrift: CGFloat = 0
    typealias Frames = [String: CGRect]
    func check(_ previous: Frames, dy: CGFloat) throws -> Frames {
      try checkInput()
      guard f.reading != nil else { throw Issue("unexpected bottom follow") }
      let height = f.contentView.bounds.height, y = f.y
      let frames = f.visibleFrames.mapValues { $0.offsetBy(dx: 0, dy: -y) }
      let sorted = frames.values.sorted { $0.minY < $1.minY }
      guard let first = sorted.first, let last = sorted.last,
        first.minY <= 22, last.maxY >= height - 22 else { throw Issue("empty viewport or edge gap") }
      for (a, b) in zip(sorted, sorted.dropFirst()) {
        guard (0...22).contains(b.minY - a.maxY) else { throw Issue("row gap or overlap: \(a) \(b)") }
      }
      var shared = 0
      for (id, frame) in previous {
        if let after = frames[id] {
          shared += 1
          let error = abs(after.minY - frame.minY + dy)
          worstDrift = max(worstDrift, error)
          guard error <= 1.5 else { throw Issue("row drift \(id) by \(error) pt") }
        } else if frame.maxY - dy > 1.5 && frame.minY - dy < height - 1.5 {
          throw Issue("missing visible row \(id)")
        }
      }
      guard previous.isEmpty || shared > 0 else { throw Issue("lost all visible rows") }
      photos.formUnion(frames.keys.filter { $0.hasSuffix("/photo") })
      return frames
    }

    // Check the native text attached to each visible row, not just IDs
    // published by the projection. Use a separate run for this extra work.
    var audited = Set<String>()
    func auditRows(_ frames: Frames) throws {
      for id in frames.keys where id.hasPrefix("a/p") {
        let parts = id.split(separator: "/")
        let index = parts[1].dropFirst()
        guard let host = f.visibleHost(id) else { throw Issue("missing host in \(id)") }
        var verified = false
        func inspect(_ node: NSView) throws {
          if let view = node as? SelectionView {
            guard !view.isHiddenOrHasHiddenAncestor, view.selectedRange().length == 0
            else { throw Issue("hidden or selected text in \(id)") }
            // The heading is now selectable too. Check its turn but still
            // require the marked body, table or code underneath it.
            if view.string == "第 \(index) 轮测试" { return }
            let expected = view.isCode ? "let value = \(index)\n" : "编号_\(index)_"
            guard view.string.contains(expected) else { throw Issue("stale text in \(id)") }
            verified = true
            return
          }
          for child in node.subviews where !child.isHidden { try inspect(child) }
        }
        try inspect(host)
        guard verified else { throw Issue("missing marked text in \(id)") }
        audited.insert(id)
      }
    }
    let count = 200, period: UInt64 = 10_000_000
    let stridePoints: CGFloat = CommandLine.arguments.contains("--fling") ? 112 : 64
    let climb = CommandLine.arguments.contains("--climb")
    let idle = CommandLine.arguments.contains("--idle")
    let burst = CommandLine.arguments.contains("--burst")
    guard !(idle && burst) else { throw Issue("choose --idle or --burst") }
    let batch = burst ? 8 : 1
    // Two accented characters match the emoji's four UTF-8 bytes and two
    // UTF-16 code units, keeping packet sizes and the final range constant.
    let marker = CommandLine.arguments.contains("--no-emoji") ? "éé" : "🙂"
    let chunks = (0..<(idle ? 0 : count * batch)).map { "继续\($0)\(marker) " }
    let packets = stride(from: 0, to: chunks.count, by: batch).map { offset in
      let lines = chunks[offset..<(offset + batch)].map {
        "{\"method\":\"item/agentMessage/delta\",\"params\":{\"threadId\":\"demo\","
          + "\"turnId\":\"t\",\"itemId\":\"live\",\"delta\":\"\($0)\"}}\n"
      }
      return Data(lines.joined().utf8)
    }
    print("motion", idle ? "idle" : burst ? "burst" : "single", count, "steps,", packets.count, "writes")
    if climb { print("continuous upward motion pt", stridePoints * CGFloat(count)) }
    let expected = seed + chunks.joined()
    let rpc = chat.rpc, event = rpc.onEvent!
    var received = [UInt64]()
    rpc.onEvent = { method, params, id in
      if method == "item/agentMessage/delta" { received.append(now()) }
      event(method, params, id)
    }
    #if TANDEM_RUST
      let direct = rpc.onDelta!
      rpc.onDelta = { received.append(now()); direct($0) }
    #endif
    rpc.startReading(pipe.fileHandleForReading, engine: .codex, useRust: true)
    let updates = f.incrementalUpdates, stamp = f.stamp
    var frames = try check([:], dy: 0)
    var late = [Double](), intervals = [Double](), layout = [Double]()
    var wake = [Double](), queued = [Double](), expirations = 0, probeDone = false
    guard let phase = UInt64(ProcessInfo.processInfo.environment["TANDEM_PROBE_PHASE_MS"] ?? "5"),
      [2, 5, 8].contains(phase) else { throw Issue("TANDEM_PROBE_PHASE_MS must be 2, 5 or 8") }
    print("probe phase ms", phase, "stride pt", stridePoints)
    let trace = WaitTrace()
    trace.spans.reserveCapacity(count * 16)
    trace.waits.reserveCapacity(count)
    window.trace = trace
    ScrollProbe.onSubmit = trace.submit
    defer { ScrollProbe.onSubmit = nil }
    f.resetScrollProbe()
    let epoch = now() + 30_000_000
    let first = epoch + phase * 1_000_000
    let probe = startProbe(first: first, period: period, end: epoch + UInt64(count) * period) {
      fired, entered, ticks in
      // Charge merged ticks to the oldest missed deadline, not the latest.
      wake.append(ms(fired, first + UInt64(expirations) * period))
      queued.append(ms(entered, fired))
      trace.waits.append(fired..<entered)
      expirations += ticks
    } finished: { probeDone = true }
    defer { probe.cancel() }
    let writer = Task.detached(priority: .userInitiated) {
      var sent = [UInt64]()
      for (i, packet) in packets.enumerated() {
        let deadline = epoch + UInt64(i) * period
        let start = now()
        if start < deadline { try await Task.sleep(nanoseconds: deadline - start) }
        sent.append(now())
        try output.write(contentsOf: packet)
      }
      return sent
    }

    live?.start(f)
    var lastTick: UInt64?
    var streamingSteps = 0
    for i in 0..<count {
      let deadline = epoch + UInt64(i) * period
      let start = now()
      if start < deadline { try await Task.sleep(nanoseconds: deadline - start) }
      else { await Task.yield() }
      let tick = now()
      if let lastTick { intervals.append(ms(tick, lastTick)) }
      lastTick = tick
      late.append(ms(tick, deadline))
      frames = try check(frames, dy: 0)
      // Reversals can hit warm hosts. A continuous climb exercises only new history.
      let up = climb || i < 32 || ((i - 32) / 6).isMultiple(of: 2)
      let dy = up ? -stridePoints : stridePoints / 2
      let target = f.y + dy
      guard target > 0, target < f.maximum - 1_000 else { throw Issue("trace reached edge") }
      let began = now()
      let stages = move(target)
      let finish = now()
      layout.append(ms(finish, began))
      frames = try check(frames, dy: dy)
      if audit { try auditRows(frames) }
      guard f.stamp == stamp, f.incrementalUpdates == updates else { throw Issue("hidden tail rendered") }
      if chat.revision > stamp && received.count < chunks.count { streamingSteps += 1 }
      trace.spans.append((.checks, tick..<began))
      trace.spans.append((.move, began..<stages.moved))
      trace.spans.append((.layout, stages.moved..<stages.laidOut))
      trace.spans.append((.display, stages.laidOut..<finish))
      trace.spans.append((.checks, finish..<now()))
    }
    live?.stop()
    let sent = try await writer.value
    try await wait("main queue probe") { probeDone }
    if idle {
      precondition(chat.lines.last?.text == seed && chat.revision == stamp && f.deferredThrough == nil)
    } else {
      try await wait("production flush") {
        chat.lines.last?.text == expected && f.deferredThrough == chat.revision
      }
      precondition(streamingSteps > 0)
    }
    reportMemory("after stream")
    _ = try check(frames, dy: 0)
    precondition(received.count == chunks.count && photos.count >= 3 && !wake.isEmpty)
    if climb {
      precondition(photos.count >= (stridePoints > 100 ? 28 : 16))
      precondition(trace.spans.contains { $0.0 == .prefetch })
    }
    precondition(chat.running && !rpc.process.isRunning && f.incrementalUpdates == updates)
    if !idle {
      report("writer lateness", sent.enumerated().map { ms($0.element, epoch + UInt64($0.offset) * period) })
      report("writer interval", zip(sent, sent.dropFirst()).map { ms($0.1, $0.0) })
      report("pipe to MainActor", received.enumerated().map { ms($0.element, sent[$0.offset / batch]) })
      if burst {
        report("pipe to last delta", sent.indices.map { ms(received[($0 + 1) * batch - 1], sent[$0]) })
      }
    }
    print("probe callbacks", wake.count, "merged", expirations - wake.count, "missing", count - expirations,
      "model commits", chat.revision - stamp)
    report("probe timer lateness", wake)
    report("probe main queue wait", queued)
    report("main lateness", late)
    report("main interval", intervals)
    report("scroll + layout + display", layout)
    f.reportScrollProbe()
    print("host reuse", f.reused)
    if audit {
      precondition(audited.count >= 40)
      if !NSWorkspace.shared.isVoiceOverEnabled { precondition(f.reused > 10) }
      print("PASS inspected", audited.count, "native reply rows")
    }
    window.trace = nil
    ScrollProbe.onSubmit = nil
    trace.report()
    live?.report()
    let click = CommandLine.arguments.contains("--jump")
    let split = CommandLine.arguments.contains("--split")
    let flush = CommandLine.arguments.contains("--flush")
    let resize = CommandLine.arguments.contains("--resize")
    if resize {
      guard burst, let mark = f.reading else { throw Issue("--resize needs --burst while reading history") }
      // Finish resizing after the writer has stopped. No later delta can
      // rescue a buffer discarded when the original column went away.
      for width: CGFloat in [670, 620, 565, 520] {
        window.setContentSize(NSSize(width: width, height: 740))
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
      }
      try await wait("paragraph prepared at the final width") {
        f.preparedParagraphLength == expected.utf16.count
      }
      try checkInput()
      guard f.bounds.width == 520, f.reading?.id == mark.id, f.deferredThrough == chat.revision,
        f.stamp == stamp, f.incrementalUpdates == updates else { throw Issue("resize lost the reader or forced catch-up") }
      print("PASS paused stream prepared after resize, width", f.bounds.width)
    }
    print("return context alpha", window.alphaValue, "visible", window.occlusionState.contains(.visible),
      "emoji", marker == "🙂", "force flush", flush)
    let afterJump = WaitTrace()
    window.trace = afterJump
    ScrollProbe.onSubmit = afterJump.submit
    // Start a fresh display sample so printing the scroll report can't
    // inflate the interval across the jump. Never light up a sleeping screen.
    let returning = live.flatMap { _ in DisplayProbe(window) }
    defer { returning?.stop() }
    let stages: (moved: UInt64, laidOut: UInt64)
    var layoutNS: UInt64 = 0, waitingNS: UInt64 = 0
    returning?.start(f)
    let returnStart = f.probeCursor
    reportMemory("before return")
    let toBottom = now()
    if click {
      clickToBottom()
      let moved = now()
      afterJump.spans.append((.move, toBottom..<moved))
      let end = moved + 2_000_000_000
      repeat {
        let before = now()
        host.layoutSubtreeIfNeeded()
        let laidOut = now()
        layoutNS += laidOut - before
        afterJump.spans.append((.layout, before..<laidOut))
        if f.reading == nil && f.stamp == chat.revision && abs(f.maximum - f.y) < 1 { break }
        guard laidOut < end else { throw Issue("jump timed out") }
        let waiting = now()
        await Task.yield()
        let resumed = now()
        waitingNS += resumed - waiting
        afterJump.spans.append((.awaitingUpdate, waiting..<resumed))
      } while true
      stages = (moved, now())
      host.displayIfNeeded()
    } else {
      stages = move(f.maximum)
    }
    let arrived = now()
    reportMemory("before flush")
    if !click {
      layoutNS = stages.laidOut - stages.moved
      afterJump.spans.append((.move, toBottom..<stages.moved))
      afterJump.spans.append((.layout, stages.moved..<stages.laidOut))
    }
    afterJump.spans.append((.display, stages.laidOut..<arrived))
    // Run separately. Explicitly flushing the transaction changes scheduling,
    // and the end of this call still doesn't prove a frame reached the display.
    let cpuBeforeFlush = clock()
    let flushStart = now()
    if flush { CATransaction.flush() }
    let returned = now()
    let cpuAfterFlush = clock()
    reportMemory("after flush")
    let returnEnd = f.probeCursor
    if flush { afterJump.spans.append((.flush, flushStart..<returned)) }
    precondition(f.stamp == chat.revision && f.incrementalUpdates == updates + (idle ? 0 : 1))
    precondition(f.reading == nil && abs(f.maximum - f.y) < 2 && !f.visibleFrames.isEmpty)
    var followUpWait = [Double](), followUpDone = false
    let released = f.pendingRemoval
    let probeStart = now()
    let timer = startProbe(first: probeStart + 2_000_000, period: 4_000_000, end: probeStart + 200_000_000) {
      fired, received, _ in
      followUpWait.append(ms(received, fired))
      afterJump.waits.append(fired..<received)
    } finished: { followUpDone = true }
    defer { timer.cancel() }
    // Keep the default mixed workload for comparison. In the isolated
    // replay let the run loop settle without forcing layout, checking
    // glyphs, committing marked text or delivering another delta.
    func settle() async throws {
      let deadline = now() + 2_000_000_000
      while !followUpDone || f.pendingRemoval != 0 {
        guard now() < deadline else { throw Issue("release after jump timed out") }
        try await Task.sleep(for: .milliseconds(5))
      }
    }
    let markedAtReturn = editor.hasMarkedText()
    if split {
      try await settle()
      reportMemory("after settle")
      returning?.stop()
      window.trace = nil
      ScrollProbe.onSubmit = nil
    }
    var firstDraw: Range<UInt64>?
    var continuationMS: Double?, unmarkMS: Double?
    if !idle && expected.utf8.count >= 1024 {
      guard let row = f.visibleHost("a/t/live/0"), let text = find(SelectionView.self, in: row),
        text.string.utf8.elementsEqual(expected.utf8), !text.visibleRect.isEmpty,
        let manager = text.layoutManager, let container = text.textContainer else {
        throw Issue("missing or stale visible tail")
      }
      let suffix = NSRange(location: text.string.utf16.count - 3, length: 2)
      let glyphs = manager.glyphRange(forCharacterRange: suffix, actualCharacterRange: nil)
      let origin = text.textContainerOrigin
      let rect = manager.boundingRect(forGlyphRange: glyphs, in: container)
        .offsetBy(dx: origin.x, dy: origin.y)
      let viewport = f.contentView.bounds
      let inFeed = text.convert(rect, to: f.contentView)
      print("return text frame", text.frame, "bounds", text.bounds, "visible", text.visibleRect,
        "origin", origin, "glyph", rect, "in feed", inFeed, "limit", viewport.maxY - f.footer,
        "parent", text.superview?.frame as Any, "through commit ms", ms(returned, toBottom))
      guard !rect.isEmpty, text.visibleRect.intersects(rect),
        inFeed.maxY <= viewport.maxY - f.footer + 1 else {
        throw Issue("last glyph not visible above composer")
      }
      print("tail visible", text.string.utf8.count, "prepared", text.usedPreparedStorage, "clicked", click)
      if CommandLine.arguments.contains("--memory"), let contents = text.layer?.contents,
        CFGetTypeID(contents as CFTypeRef) == CGImage.typeID {
        let image = contents as! CGImage
        print("return layer pixels", image.width, image.height, "bytes", image.bytesPerRow * image.height,
          "scale", window.backingScaleFactor)
      }
      if resize && !text.usedPreparedStorage { throw Issue("missed resized paragraph on return") }
      if text.usedPreparedStorage {
        let draw = text.firstDrawMS.map { String(format: "%.3f", $0) } ?? "not observed"
        print("return paragraph UTF16 prepared", text.preparedLength, "final", expected.utf16.count,
          "handoff ms", text.handoffMS, "measure total ms", text.measuredMS, "first draw ms", draw)
        firstDraw = text.firstDrawSpan
      }
      if click {
        let more = "仍在输出🙂"
        let started = now()
        chat.event("item/agentMessage/delta", ["threadId": "demo", "turnId": "t",
          "itemId": "live", "delta": more], nil)
        chat.flushText()
        try await wait("stream after click") { f.stamp == chat.revision }
        host.layoutSubtreeIfNeeded()
        continuationMS = ms(now(), started)
        guard text.string.utf8.elementsEqual((expected + more).utf8), f.reading == nil,
          abs(f.maximum - f.y) < 1, !text.visibleRect.isEmpty else { throw Issue("lost follow after click") }
      }
    }
    if !click || editor.hasMarkedText() {
      try checkInput()
      let started = now()
      editor.unmarkText()
      editor.didChangeText()
      unmarkMS = ms(now(), started)
    }
    precondition(chat.draft == "周末")
    if !split {
      try await settle()
      returning?.stop()
    }
    guard !followUpWait.isEmpty, f.reading == nil, abs(f.maximum - f.y) < 1,
      !f.visibleFrames.isEmpty, chat.draft == "周末" else { throw Issue("unstable after jump") }
    window.trace = nil
    ScrollProbe.onSubmit = nil
    print("return to bottom ms", ms(arrived, toBottom), "move", ms(stages.moved, toBottom),
      "layout", ms(layoutNS, 0), "await", ms(waitingNS, 0), "display", ms(arrived, stages.laidOut))
    if flush { print("return through CA flush ms", ms(returned, toBottom), "flush", ms(returned, flushStart)) }
    if flush {
      print("return flush process CPU ms", Double(cpuAfterFlush - cpuBeforeFlush) * 1000 / Double(CLOCKS_PER_SEC))
    }
    print("follow-up workload", split ? "quiet" : "mixed", "marked at return", markedAtReturn)
    if let continuationMS { print("continued output to layout elapsed ms", continuationMS) }
    if let unmarkMS { print("commit marked text sync ms", unmarkMS) }
    print("released after jump", released, "hosts; samples", followUpWait.count)
    // Report only after the follow-up queue probe has finished.
    f.reportReturnProbe(from: returnStart, to: returnEnd)
    if let firstDraw {
      print("return nested first draw ms", ScrollProbe.overlapMS(firstDraw, toBottom..<returned))
      if flush {
        print("return nested first draw within flush ms", ScrollProbe.overlapMS(firstDraw, flushStart..<returned))
      }
    }
    report("follow-up main queue wait", followUpWait)
    afterJump.report(returnInterval: toBottom..<returned)
    returning?.report()
    if CommandLine.arguments.contains("--capture") || CommandLine.arguments.contains("--sample") {
      let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
      host.cacheDisplay(in: host.bounds, to: bitmap)
      try bitmap.representation(using: .png, properties: [:])!.write(
        to: URL(fileURLWithPath: root).appendingPathComponent("after-jump.png"))
    }
    // Outside the timed return, reverse across several backing boundaries.
    // Keep the same selection and validate ink as well as TextKit geometry.
    if CommandLine.arguments.contains("--sample") {
      guard let row = f.visibleHost("a/t/live/0"), let text = find(SelectionView.self, in: row),
        let manager = text.layoutManager, let container = text.textContainer
      else { throw Issue("missing long paragraph") }
      guard let contents = text.layer?.contents, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID
      else { throw Issue("missing native paragraph surface") }
      let pixels = NSBitmapImageRep(cgImage: contents as! CGImage)
      try pixels.representation(using: .png, properties: [:])!.write(
        to: URL(fileURLWithPath: root).appendingPathComponent("text-layer.png"))
      let backingFrame = text.frame
      guard backingFrame.height <= ceil(f.contentView.bounds.height) + 192 else {
        throw Issue("return allocated more than the viewport and its margins")
      }
      for distance: CGFloat in [8, 16, 24, 8, 0] {
        move(f.maximum - distance)
        CATransaction.flush()
        guard text.frame == backingFrame, text.layer?.contents as AnyObject? === contents as AnyObject else {
          throw Issue("small scroll rebuilt the covered paragraph surface")
        }
      }
      let source = text.string as NSString
      let token = source.range(of: "继续1598")
      guard token.location != NSNotFound else { throw Issue("missing tail token") }
      text.setSelectedRange(token)
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      var origins = Set<CGFloat>()
      for distance: CGFloat in [0, 290, 640, 1260, 1950, 720, 0] {
        move(f.maximum - distance)
        try await Task.sleep(for: .milliseconds(24))
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let visible = text.visibleRect.insetBy(dx: 10, dy: 20)
        let origin = text.textContainerOrigin
        let point = NSPoint(x: visible.midX - origin.x, y: visible.midY - origin.y)
        let glyph = manager.glyphIndex(for: point, in: container)
        let line = manager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
          .offsetBy(dx: origin.x, dy: origin.y).intersection(visible)
        guard line.width > 120, line.height > 5, text.selectedRange() == token,
          text.bounds.height <= ceil(f.contentView.bounds.height) + 352,
          f.visibleHost("a/t/live/0") === row, text.string == expected,
          let image = text.bitmapImageRepForCachingDisplay(in: line.integral)
        else { throw Issue("missing visible line or lost selection during scroll") }
        text.cacheDisplay(in: line.integral, to: image)
        var ink = 0
        for y in stride(from: 0, to: image.pixelsHigh, by: 2) {
          for x in stride(from: 0, to: image.pixelsWide, by: 2) {
            if let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
              color.alphaComponent > 0.3 && color.brightnessComponent < 0.8 { ink += 1 }
          }
        }
        guard ink > 15 else { throw Issue("empty glyphs in the visible slice") }
        let index = manager.characterIndexForGlyph(at: glyph)
        let box = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        let hit = text.characterIndexForInsertion(at:
          NSPoint(x: box.minX + box.width * 0.25 + origin.x, y: box.midY + origin.y))
        guard hit != NSNotFound, abs(hit - index) <= 2 else {
          throw Issue("text hit testing shifted at viewport boundary")
        }
        origins.insert(text.frame.minY)
      }
      guard origins.count >= 4, text.writeSelection(to: board, types: text.writablePasteboardTypes),
        board.string(forType: .string) == source.substring(with: token) else {
        throw Issue("lost selected text after reversing direction")
      }
      print("PASS long paragraph ink, hit testing and selection across", origins.count, "backing regions")
    }
    if CommandLine.arguments.contains("--backing-trace") {
      guard let row = f.visibleHost("a/t/live/0"), let text = find(SelectionView.self, in: row),
        let paragraph = text.superview, let manager = text.layoutManager, let container = text.textContainer,
        var previous = text.layer?.contents as AnyObject?
      else { throw Issue("missing prepared paragraph for backing trace") }
      let steps: [CGFloat] = [8, 16, 24, 32]
      let count = 96
      var distance: CGFloat = 0
      var redraws = 0
      var timings = [Double]()
      for i in 0..<(2 * count) {
        let step = steps[i < count ? i % steps.count : (2 * count - i - 1) % steps.count]
        distance += i < count ? step : -step
        let start = now()
        move(f.maximum - distance)
        CATransaction.flush()
        timings.append(ms(now(), start))
        let visible = paragraph.convert(f.contentView.bounds, from: f.contentView).intersection(paragraph.bounds)
        let backing = paragraph.convert(text.bounds, from: text)
        guard abs(f.maximum - f.y - distance) < 1, !visible.isEmpty, backing.contains(visible),
          abs(text.textContainerOrigin.y + text.frame.minY) < 1,
          let contents = text.layer?.contents as AnyObject?, CFGetTypeID(contents) == CGImage.typeID
        else { throw Issue("paragraph surface did not cover the scroll position") }
        if contents !== previous {
          redraws += 1
          previous = contents
          let image = contents as! CGImage
          let scale = window.backingScaleFactor
          let index = manager.glyphIndex(for: NSPoint(x: 0, y: visible.midY), in: container)
          let line = manager.lineFragmentUsedRect(forGlyphAt: index, effectiveRange: nil)
            .offsetBy(dx: text.textContainerOrigin.x, dy: text.textContainerOrigin.y)
          let sample = CGRect(x: line.minX * scale, y: line.minY * scale,
            width: min(line.width, 120) * scale, height: line.height * scale).integral
          guard let slice = image.cropping(to: sample) else { throw Issue("missing bitmap line") }
          let pixels = NSBitmapImageRep(cgImage: slice)
          let ink = stride(from: 0, to: pixels.pixelsHigh, by: 4).contains { y in
            stride(from: 0, to: pixels.pixelsWide, by: 4).contains { x in
              pixels.colorAt(x: x, y: y)?.alphaComponent ?? 0 > 0.4
            }
          }
          guard ink else { throw Issue("missing ink in committed paragraph surface") }
        }
      }
      guard distance == 0, abs(f.y - f.maximum) < 1, text.string == expected else {
        throw Issue("round trip changed the paragraph or failed to return")
      }
      report("paragraph scroll and CA flush", timings)
      print("PASS paragraph backing trace", timings.count, "steps", redraws, "redraws, total ms",
        timings.reduce(0, +))
    }
    print("PASS", received.count, "deltas,", streamingSteps, "concurrent steps,", photos.count,
      "photo rows, max drift pt", worstDrift, idle ? "idle," : "single catch-up,", "Chinese composition committed")
  }
}
