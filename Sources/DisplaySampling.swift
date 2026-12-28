import AppKit
import QuartzCore

struct ScrollSamples {
  var touches = 0, momentum = 0, flings = 0, endings = 0, reversals = 0
  var direction = 0
  var lastEvent: Double?
  var previous: Double?, priorBudget: Double?
  var gaps = [Double](), budgets = [Double]()
  var moved = 0, late = 0
  var lastY: CGFloat?

  mutating func wheel(_ phase: NSEvent.Phase, _ inertia: NSEvent.Phase, dy: CGFloat, at now: Double) {
    if inertia.contains(.ended) { endings += 1 }
    if inertia.contains(.began) { flings += 1 }
    guard dy != 0 else { return }
    if !inertia.intersection([.began, .changed]).isEmpty {
      momentum += 1
    } else if !phase.intersection([.began, .changed]).isEmpty {
      touches += 1
      let sign = dy > 0 ? 1 : -1
      if direction != 0 && sign != direction { reversals += 1 }
      direction = sign
    } else { return }
    lastEvent = now
  }

  // Include the first callback after a stall. Exclude idle time between gestures.
  mutating func tick(_ now: Double, budget: Double, y: CGFloat) {
    defer { previous = now; priorBudget = budget; lastY = y }
    guard let previous, let lastEvent, previous - lastEvent <= 0.12,
      let priorBudget, now > previous, priorBudget > 0 else { return }
    let gap = now - previous
    gaps.append(gap * 1000)
    budgets.append(priorBudget * 1000)
    if gap > 1.5 * priorBudget { late += 1 }
    if y != lastY { moved += 1 }
  }

  func report(maxHz: Int, interrupted: Bool, simulated: Bool) -> String {
    var lines = [String]()
    if simulated { lines.append("自测或虚拟环境，不作为真机验收。") }
    if interrupted { lines.append("窗口失焦、遮挡、换屏或休眠，本次采样无效。") }
    lines.append("屏幕上限 \(maxHz) Hz · 触摸滚动事件 \(touches) 次 · 方向变化 \(reversals) 次")
    lines.append("惯性事件 \(momentum) 次 · 开始 \(flings) 次 · 结束 \(endings) 次")
    if touches == 0 || flings == 0 || momentum == 0 || endings == 0 {
      lines.append("未采到完整惯性过程，请快速滑动后松手，等滚动停止。")
    }
    if gaps.count >= 30 && moved >= 10 {
      let g = gaps.sorted(), b = budgets.sorted()
      func p(_ x: Double) -> Double { g[Int(ceil(x * Double(g.count))) - 1] }
      lines.append(String(format: "滚动段 %d 个回调间隔 · 目标间隔中位数 %.2f ms", g.count, b[b.count / 2]))
      lines.append(String(format: "回调间隔 P50 %.2f · P95 %.2f · 最大 %.2f ms", p(0.5), p(0.95), p(1)))
      lines.append("超过当次目标间隔 1.5 倍 \(late) 次 · 超过 16.67 ms \(g.filter { $0 > 16.67 }.count) 次")
      let high = gaps.indices.filter { (8.1...8.5).contains(budgets[$0]) }.map { gaps[$0] }.sorted()
      if maxHz < 120 || high.count < 30 {
        lines.append("120 Hz 目标回调样本不足，请检查显示器刷新率和低电量模式。")
      } else {
        let p95 = high[Int(ceil(Double(high.count) * 0.95)) - 1]
        lines.append(String(format: "120 Hz 目标段 %d 个间隔 · P95 %.2f ms", high.count, p95))
      }
    } else { lines.append("有效滚动样本不足，请在消息区连续上下滚动。") }
    lines.append("仅记录本窗口的滚动阶段和显示回调，无法确认输入设备或实际上屏帧率。")
    return lines.joined(separator: "\n")
  }
}

// Only observe wheel events sent to Tandem's own window. The sampler is
// idle until explicitly started and retains no text, coordinates or paths.
final class TandemWindow: NSWindow {
  weak var recorder: SessionSampler?
  override func sendEvent(_ event: NSEvent) {
    if event.type == .scrollWheel && event.hasPreciseScrollingDeltas { recorder?.record(event) }
    super.sendEvent(event)
  }
}

@MainActor final class SessionSampler: NSObject, ObservableObject {
  @Published private(set) var report = ""
  @Published private(set) var active = false
  private weak var window: NSWindow?
  #if LEGACY_SETTINGS
    private var wheelMonitor: Any?
  #endif
  private weak var scroll: NSScrollView?
  private var link: CADisplayLink?
  private var samples = ScrollSamples()
  private var hz = 0, cpuStart: clock_t = 0
  private var started = 0.0
  private var invalid = false
  private var sourceScreen: NSScreen?
  private var finishTask: Task<Void, Never>?

  func start(_ window: NSWindow, done: @escaping @MainActor () -> Void) {
    guard !active else { return }
    func find(_ root: NSView) -> NSScrollView? {
      if root.isHidden { return nil }
      if let scroll = root as? NSScrollView, scroll.identifier?.rawValue == "Tandem.Transcript" {
        return scroll
      }
      for child in root.subviews { if let v = find(child) { return v } }
      return nil
    }
    guard let root = window.contentView, let view = find(root), let screen = window.screen,
      screen.maximumFramesPerSecond > 0 else {
      report = "请先在主窗口打开一段长会话。"
      done()
      return
    }
    self.window = window
    scroll = view
    sourceScreen = screen
    hz = screen.maximumFramesPerSecond
    samples = ScrollSamples()
    invalid = false
    active = true
    report = "采样中，请在消息区上下滚动，快速滑动后松手，等待惯性停止。"
    #if LEGACY_SETTINGS
      // The existing main window belongs to the executable, not this UI module.
      wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self, weak window] event in
        if let window, event.window === window, event.hasPreciseScrollingDeltas { self?.record(event) }
        return event
      }
    #else
      (window as? TandemWindow)?.recorder = self
    #endif
    for name in [NSWindow.didChangeScreenNotification, NSWindow.didChangeOcclusionStateNotification,
                 NSWindow.didResignKeyNotification] {
      NotificationCenter.default.addObserver(self, selector: #selector(interrupted), name: name, object: window)
    }
    NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(interrupted),
      name: NSWorkspace.screensDidSleepNotification, object: nil)
    let display = view.displayLink(target: self, selector: #selector(tick(_:)))
    let fps = Float(min(120, hz))
    display.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, fps), maximum: fps, preferred: fps)
    started = CACurrentMediaTime()
    cpuStart = clock()
    link = display
    display.add(to: .main, forMode: .common)
    finishTask = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .seconds(20)) } catch { return }
      self?.stop()
      done()
    }
  }
  @objc private func interrupted(_ note: Notification) { invalid = true }
  @objc private func tick(_ display: CADisplayLink) {
    guard let scroll, !scroll.isHiddenOrHasHiddenAncestor, scroll.window === window,
      window?.screen === sourceScreen, window?.isKeyWindow == true,
      window?.occlusionState.contains(.visible) == true else { invalid = true; return }
    samples.tick(CACurrentMediaTime(), budget: display.targetTimestamp - display.timestamp,
      y: scroll.contentView.bounds.minY)
  }
  func record(_ event: NSEvent) {
    guard let clip = scroll?.contentView, clip.bounds.contains(clip.convert(event.locationInWindow, from: nil))
    else { return }
    samples.wheel(event.phase, event.momentumPhase, dy: event.scrollingDeltaY, at: CACurrentMediaTime())
  }
  func stop() {
    guard active else { return }
    let duration = CACurrentMediaTime() - started
    let seconds = Double(clock() - cpuStart) / Double(CLOCKS_PER_SEC)
    link?.invalidate()
    link = nil
    finishTask?.cancel()
    finishTask = nil
    #if LEGACY_SETTINGS
      if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
      wheelMonitor = nil
    #else
      (window as? TandemWindow)?.recorder = nil
    #endif
    active = false
    NotificationCenter.default.removeObserver(self)
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    var vm: Int32 = 0, size = MemoryLayout<Int32>.size
    let simulated = sysctlbyname("kern.hv_vmm_present", &vm, &size, nil, 0) == 0 && vm != 0
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    report = samples.report(maxHz: hz, interrupted: invalid || duration < 19.9, simulated: simulated)
      + String(format: "\n采样 %.1f 秒 · 进程 CPU %.2f 秒 · 启动以来峰值内存 %.0f MiB",
        duration, seconds, Double(usage.ru_maxrss) / 1_048_576)
  }
}
