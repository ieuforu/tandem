import AppKit
import QuartzCore

// Read only our own process, at the two endpoints. Nothing here runs per frame.
struct SamplingSnapshot {
  let time: Double
  let cpu: Double?
  let footprint: Double?, peakRSS: Double?
  let wakeups: UInt64?

  static func capture() -> Self {
    let time = CACurrentMediaTime()
    var usage = rusage(), info = rusage_info_v0()
    let hasUsage = getrusage(RUSAGE_SELF, &usage) == 0
    let hasInfo = withUnsafeMutablePointer(to: &info) { p in
      p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
        proc_pid_rusage(getpid(), RUSAGE_INFO_V0, $0) == 0
      }
    }
    func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
    return Self(time: time, cpu: hasUsage ? seconds(usage.ru_utime) + seconds(usage.ru_stime) : nil,
      footprint: hasInfo ? Double(info.ri_phys_footprint) / 1_048_576 : nil,
      peakRSS: hasUsage ? Double(usage.ru_maxrss) / 1_048_576 : nil,
      wakeups: hasInfo ? info.ri_interrupt_wkups : nil)
  }

  func report(since start: Self) -> String {
    let duration = time - start.time
    var work = String(format: "采样 %.1f 秒", duration)
    if let cpu, let initial = start.cpu, cpu >= initial {
      work += String(format: " · 进程 CPU %.2f 秒", cpu - initial)
    } else { work += " · 进程 CPU 未知" }
    if let wakeups, let initial = start.wakeups, wakeups >= initial {
      work += " · 中断唤醒 \(wakeups - initial) 次"
    }
    var memory = "进程内存占用未知"
    if let footprint, let initial = start.footprint {
      memory = String(format: "内存占用 %.1f → %.1f MiB（%+.1f）", initial, footprint, footprint - initial)
    }
    if let peakRSS { memory += String(format: " · 启动以来峰值 RSS %.0f MiB", peakRSS) }
    return work + "\n" + memory
  }
}

struct ScrollSamples {
  struct Interval {
    let gap: Double, budget: Double
    let moved: Bool
    let changeGap: Double?
  }
  var touches = 0, momentum = 0, flings = 0, endings = 0, reversals = 0
  var direction = 0
  private var momentumStarted = false, completedFling = false
  private var lastEvent: Double?, lastChange: Double?
  private var previous: (time: Double, budget: Double, y: CGFloat)?
  private(set) var intervals = [Interval]()

  init(capacity: Int = 0) {
    intervals.reserveCapacity(capacity)
  }

  // Check at the endpoints only. Notifications invalidate changes in between.
  @MainActor static func visibleDisplay(_ window: NSWindow?) -> CGDirectDisplayID? {
    guard let window, window.isKeyWindow, window.isVisible, window.isOnActiveSpace,
      window.alphaValue > 0, window.occlusionState.contains(.visible),
      let id = (window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
      CGDisplayIsActive(id) != 0, CGDisplayIsAsleep(id) == 0 else { return nil }
    return id
  }

  mutating func wheel(_ phase: NSEvent.Phase, _ inertia: NSEvent.Phase, dy: CGFloat, at now: Double) {
    if phase.contains(.began) || inertia.contains(.cancelled) { momentumStarted = false }
    if inertia.contains(.began) {
      flings += 1
      momentumStarted = touches > 0
    }
    if inertia.contains(.ended) {
      endings += 1
      if momentumStarted { completedFling = true }
      momentumStarted = false
    }
    if !phase.intersection([.began, .ended, .cancelled]).isEmpty ||
      !inertia.intersection([.ended, .cancelled]).isEmpty {
      previous = nil
      lastEvent = nil
      lastChange = nil
    }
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

  // Anchor the interval at an active callback. A new event cannot retroactively
  // activate an idle callback. Keep a delayed next callback, even after 120 ms.
  mutating func tick(_ now: Double, budget: Double, y: CGFloat) {
    guard now.isFinite, y.isFinite else { return }
    if let previous {
      guard now > previous.time else { return }
      let moved = y != previous.y
      intervals.append(Interval(gap: (now - previous.time) * 1000, budget: previous.budget * 1000,
        moved: moved, changeGap: moved ? lastChange.map { (now - $0) * 1000 } : nil))
      if moved { lastChange = now }
    }
    guard let lastEvent, now >= lastEvent, now - lastEvent <= 0.12,
      budget.isFinite, budget > 0 else {
      previous = nil
      lastChange = nil
      return
    }
    previous = (now, budget, y)
  }

  func report(maxHz: Int, interrupted: Bool, from start: SamplingSnapshot, to end: SamplingSnapshot) -> String {
    var vm: Int32 = 0, size = MemoryLayout<Int32>.size
    let simulated = (sysctlbyname("kern.hv_vmm_present", &vm, &size, nil, 0) == 0 && vm != 0)
      || ProcessInfo.processInfo.environment["CI"] == "true"
    return report(maxHz: maxHz, interrupted: interrupted || end.time - start.time < 19.9, simulated: simulated)
      + "\n" + end.report(since: start) + "\n进程统计包含空闲时段和采样开销，未测量实际能耗。"
  }

  func report(maxHz: Int, interrupted: Bool, simulated: Bool) -> String {
    var lines = [String]()
    if simulated { lines.append("自测或虚拟环境，不作为真机验收。") }
    if interrupted { lines.append("窗口失焦、遮挡、换屏、休眠或提前结束，本次采样无效。") }
    lines.append("屏幕上限 \(maxHz) Hz · 触摸滚动事件 \(touches) 次 · 方向变化 \(reversals) 次")
    lines.append("惯性事件 \(momentum) 次 · 开始 \(flings) 次 · 结束 \(endings) 次")
    if !completedFling || momentum == 0 {
      lines.append("未采到完整惯性过程，请快速滑动后松手，等滚动停止。")
    }
    let moved = intervals.filter(\.moved).count
    let duration = intervals.reduce(0.0) { $0 + $1.gap } / 1000
    lines.append(String(format: "滚动段 %.2f 秒 · %d 个回调间隔 · 位置变化 %d 次", duration, intervals.count, moved))
    if intervals.count >= 30 && moved >= 10 {
      let g = intervals.map(\.gap).sorted(), b = intervals.map(\.budget).sorted()
      func p(_ sorted: [Double], _ x: Double) -> Double { sorted[Int(ceil(x * Double(sorted.count))) - 1] }
      lines.append(String(format: "目标间隔中位数 %.2f ms · 回调 P50 %.2f · P95 %.2f · 最大 %.2f ms",
        p(b, 0.5), p(g, 0.5), p(g, 0.95), p(g, 1)))
      let late = intervals.filter { $0.gap > 1.5 * $0.budget }.count
      lines.append("超过当次目标间隔 1.5 倍 \(late) 次 · 超过 16.67 ms \(g.filter { $0 > 16.67 }.count) 次")
      let changes = intervals.compactMap(\.changeGap).sorted()
      if changes.count >= 10 {
        lines.append(String(format: "相邻位置变化 %d 个间隔 · P95 %.2f ms", changes.count, p(changes, 0.95)))
      }
      let high = intervals.filter { (8.1...8.5).contains($0.budget) }
      let highMoved = high.filter(\.moved).count
      if maxHz < 120 || high.count < 30 || highMoved < 10 {
        lines.append("120 Hz 目标回调样本不足（\(high.count) 个间隔，位置变化 \(highMoved) 次）。请检查刷新率和低电量模式。")
      } else {
        lines.append(String(format: "120 Hz 目标段 %d 个间隔 · 位置变化 %d 次 · 回调 P95 %.2f ms",
          high.count, highMoved, p(high.map(\.gap).sorted(), 0.95)))
      }
    } else { lines.append("有效滚动样本不足，请在消息区连续上下滚动。") }
    lines.append("显示回调和位置变化无法确认输入设备或实际上屏帧率。")
    return lines.joined(separator: "\n")
  }
}

// Only observe wheel events sent to Tandem's own window. The sampler is
// idle until explicitly started and retains no text, coordinates or paths.
final class TandemWindow: NSWindow {
  weak var recorder: SessionSampler?
  override func sendEvent(_ event: NSEvent) {
    if event.type == .scrollWheel, let recorder, event.hasPreciseScrollingDeltas { recorder.record(event) }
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
  private var hz = 0
  private var baseline: SamplingSnapshot?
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
    samples = ScrollSamples(capacity: min(120, hz) * 20)
    invalid = ScrollSamples.visibleDisplay(window) == nil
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
    baseline = .capture()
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
    guard active, let baseline else { return }
    let end = SamplingSnapshot.capture()
    self.baseline = nil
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
    let interrupted = invalid || window?.screen !== sourceScreen || ScrollSamples.visibleDisplay(window) == nil
    report = samples.report(maxHz: hz, interrupted: interrupted, from: baseline, to: end)
    samples = ScrollSamples()
  }
}
