import AppKit

// Build with Sources/DisplaySampling.swift. No NSApplication, windows or generated input.
@main struct DisplaySamplingTest {
  static func main() {
    let fast = 1.0 / 120, slow = 1.0 / 60
    var sample = ScrollSamples()
    sample.tick(0, budget: fast, y: 0)
    sample.wheel(.changed, [], dy: 1, at: 5)
    sample.tick(5, budget: fast, y: 1)
    precondition(sample.intervals.isEmpty, "idle callback before a gesture")
    sample.tick(5.25, budget: slow, y: 2)
    sample.tick(5.5, budget: slow, y: 2)
    precondition(sample.intervals.count == 1 && sample.intervals[0].gap == 250)
    precondition(sample.intervals[0].budget == fast * 1000, "stall uses prior callback's target")
    sample.wheel(.began, [], dy: 1, at: 6)
    sample.tick(6, budget: fast, y: 3)
    sample.wheel(.ended, [], dy: 0, at: 6.001)
    sample.tick(6.01, budget: fast, y: 3)
    sample.wheel([], .began, dy: 1, at: 6.02)
    sample.tick(6.02, budget: fast, y: 4)
    sample.wheel([], .ended, dy: 0, at: 6.021)
    sample.tick(6.03, budget: fast, y: 4)
    precondition(sample.intervals.count == 1, "zero-delta endings must stop the active segment")
    let short = sample.report(maxHz: 120, interrupted: true, simulated: true)
    precondition(short.contains("采样无效") && short.contains("不足") && short.contains("虚拟"))
    precondition(!short.contains("P95"))

    var incomplete = ScrollSamples()
    incomplete.wheel([], .ended, dy: 0, at: 0)
    incomplete.wheel(.began, [], dy: 1, at: 1)
    incomplete.wheel([], .began, dy: 1, at: 1.01)
    let partialFling = incomplete.report(maxHz: 120, interrupted: false, simulated: true)
    precondition(partialFling.contains("未采到完整惯性过程"))

    var mixed = ScrollSamples()
    for i in 0...80 {
      let t = i < 40 ? Double(i) * fast : 40 * fast + Double(i - 40) * slow
      mixed.wheel(.changed, [], dy: 1, at: t)
      mixed.tick(t, budget: i < 40 ? fast : slow, y: CGFloat(max(0, i - 40)))
    }
    let stationary = mixed.report(maxHz: 120, interrupted: false, simulated: true)
    precondition(stationary.contains("120 Hz 目标回调样本不足（40 个间隔，位置变化 0 次）"))

    var moving = ScrollSamples()
    for i in 0...120 {
      let t = Double(i) * fast
      moving.wheel(i < 30 ? .changed : [], i == 30 ? .began : i > 30 ? .changed : [],
        dy: i < 12 ? 1 : -1, at: t)
      moving.tick(t, budget: fast, y: CGFloat(i / 2))
    }
    moving.wheel([], .ended, dy: 0, at: 1.01)
    let report = moving.report(maxHz: 120, interrupted: false, simulated: true)
    precondition(moving.reversals == 1 && moving.flings == 1 && moving.endings == 1)
    precondition(report.contains("120 Hz 目标段 120 个间隔 · 位置变化 60 次 · 回调 P95 8.33 ms"))
    precondition(report.contains("相邻位置变化 59 个间隔 · P95 16.67 ms") && !report.contains("不足"))
    precondition(moving.report(maxHz: 60, interrupted: false, simulated: true).contains("120 Hz 目标回调样本不足"))

    let a = SamplingSnapshot(time: 2, cpu: 10, footprint: 42.0, peakRSS: 99, wakeups: 20)
    let b = SamplingSnapshot(time: 22, cpu: 11.5, footprint: 40.0, peakRSS: 99, wakeups: 25)
    let resources = b.report(since: a)
    precondition(resources.contains("CPU 1.50 秒") && resources.contains("中断唤醒 5 次"))
    precondition(resources.contains("42.0 → 40.0 MiB（-2.0）"))
    let missing = SamplingSnapshot(time: 3, cpu: nil, footprint: nil, peakRSS: nil, wakeups: nil)
    let partial = moving.report(maxHz: 120, interrupted: false, from: a, to: missing)
    precondition(partial.contains("采样无效") && partial.contains("内存占用未知") && !partial.contains("中断唤醒"))
    let current = SamplingSnapshot.capture()
    precondition(current.cpu != nil && (current.footprint ?? 0) > 0 && current.wakeups != nil)
    print("PASS synthetic display intervals, active motion, process snapshots. LIVE DISPLAY UNVERIFIED")
  }
}
