import Foundation
#if canImport(AppKit)
import AppKit
import QuartzCore
#endif

// Only the display link consumes this policy. AppKit keeps control of
// scrolling; a requested cadence is not a measurement of presented frames.
enum StreamRate {
  static func target(screen: Int, preference: Int, lowPower: Bool, hot: Bool) -> Int {
    let available = screen > 0 ? min(screen, 120) : 60
    if lowPower || hot { return min(30, available) }
    return min(available, preference == 30 || preference == 60 ? preference : 120)
  }
}

// A clock owns exactly one pending action and its timeout. Its window owns
// neither. Clients on the same window share one display link and rate policy.
@MainActor final class DeltaClock {
  private var fallback: Task<Void, Never>?
  private var delivery: ((TimeInterval?) -> Void)?
  weak private(set) var view: NSView?
  #if canImport(AppKit)
  @MainActor private final class WindowFrames {
    private static let sources = NSMapTable<NSWindow, WindowFrames>.weakToWeakObjects()

    static func shared(for window: NSWindow) -> WindowFrames {
      if let frames = sources.object(forKey: window) { return frames }
      let frames = WindowFrames(window)
      sources.setObject(frames, forKey: window)
      return frames
    }

    private final class Tick: NSObject {
      weak var frames: WindowFrames?
      @MainActor @objc func fire(_ sender: CADisplayLink) {
        frames?.fire(sender)
      }
    }

    private struct Request {
      weak var clock: DeltaClock?
      let ticket: UInt64
      let prefetch: Bool
    }

    private(set) weak var window: NSWindow?
    private let link: CADisplayLink
    private weak var lastScreen: NSScreen?
    private var nextPolicyCheck: CFTimeInterval = 0
    private(set) var requestedRate = 0
    private var sequence: UInt64 = 0
    private var pending: [Request] = []

    private init(_ window: NSWindow) {
      self.window = window
      let target = Tick()
      link = window.displayLink(target: target, selector: #selector(Tick.fire(_:)))
      target.frames = self
      link.isPaused = true
      link.add(to: .main, forMode: .common)
    }

    isolated deinit { link.invalidate() }

    func updateRate(on screen: NSScreen) {
      let now = CACurrentMediaTime()
      guard lastScreen !== screen || now >= nextPolicyCheck else { return }
      nextPolicyCheck = now + 1
      lastScreen = screen
      let process = ProcessInfo.processInfo
      let rate = StreamRate.target(screen: screen.maximumFramesPerSecond,
        preference: UserDefaults.standard.integer(forKey: "Tandem.streamRate"),
        lowPower: process.isLowPowerModeEnabled, hot: process.thermalState.rawValue >= 2)
      if requestedRate != rate {
        let target = Float(rate)
        link.preferredFrameRateRange = CAFrameRateRange(
          minimum: min(30, target), maximum: target, preferred: target)
        requestedRate = rate
      }
    }

    func request(_ clock: DeltaClock, prefetch: Bool) -> UInt64 {
      sequence &+= 1
      pending.append(Request(clock: clock, ticket: sequence, prefetch: prefetch))
      if link.isPaused { link.isPaused = false }
      return sequence
    }

    func remove(_ ticket: UInt64) {
      pending.removeAll { $0.ticket == ticket }
      if pending.isEmpty { link.isPaused = true }
    }

    private func fire(_ sender: CADisplayLink) {
      guard sender === link, !sender.isPaused else { return }
      let deadline = sender.targetTimestamp
      let batch = pending
      pending = []
      // A callback may cancel, move or rearm any participant. Only deliver
      // the original tickets, with speculative mounts after visible updates.
      for prefetch in [false, true] {
        for request in batch where request.prefetch == prefetch {
          guard let clock = request.clock, clock.frames === self, clock.ticket == request.ticket else { continue }
          clock.ticket = nil
          let attached = window != nil && clock.view?.window === window && clock.view?.isHiddenOrHasHiddenAncestor == false
          clock.deliver(attached ? deadline : nil)
        }
      }
      if pending.isEmpty { link.isPaused = true }
    }
  }

  private var frames: WindowFrames?
  private var ticket: UInt64?
  // A suspended batch has only its timer, including after a rebind.
  private var prefetch: Bool?

  isolated deinit {
    if let ticket { frames?.remove(ticket) }
    fallback?.cancel()
  }

  private func detach() {
    if let ticket { frames?.remove(ticket) }
    ticket = nil
    frames = nil
  }

  func bind(_ next: NSView?) {
    guard next !== view || frames?.window !== next?.window || (next == nil && frames != nil) else { return }
    detach()
    view = next
    // A detached transcript keeps its timer, even with a pending batch.
    if delivery != nil { armDisplay() }
  }

  // Prewarm once, outside a SwiftUI update and before the first text delta.
  func prepare() {
    guard frames == nil, let view else { return }
    DispatchQueue.main.async { [weak self, weak view] in
      guard let self, let view, self.view === view, self.frames == nil else { return }
      self.armDisplay()
    }
  }

  private func armDisplay() {
    guard let view, !view.isHiddenOrHasHiddenAncestor, let window = view.window,
      window.isVisible, !window.isMiniaturized, let screen = window.screen else { return }
    if frames?.window !== window {
      detach()
      frames = WindowFrames.shared(for: window)
    }
    frames?.updateRate(on: screen)
    if let prefetch, ticket == nil { ticket = frames?.request(self, prefetch: prefetch) }
  }
  #else
  func bind(_ next: NSView?) { view = next }
  func prepare() {}
  #endif

  // Only pace text while the user is following the visible answer. A timer
  // fallback, a hidden page or a reader scrolling up always drains at once.
  var visibleRate: Int {
    #if canImport(AppKit)
      guard let frames, frames.requestedRate > 0, let view, !view.isHiddenOrHasHiddenAncestor,
        let window = view.window, frames.window === window, !window.inLiveResize, window.occlusionState.contains(.visible),
        !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return 0 }
      if let scroll = view as? NSScrollView, let document = scroll.documentView,
        document.bounds.maxY - scroll.documentVisibleRect.maxY > 3 { return 0 }
      return frames.requestedRate
    #else
      return 0
    #endif
  }

  func schedule(suspended: Bool, _ action: @escaping (Bool) -> Void) {
    schedule(suspended: suspended, prefetch: false) { action($0 != nil) }
  }

  // CADisplayLink.targetTimestamp and CACurrentMediaTime() share a clock.
  // No target is available for a timeout or a detached view.
  func schedulePrefetch(_ action: @escaping (TimeInterval?) -> Void) {
    schedule(suspended: false, prefetch: true, action)
  }

  private func schedule(suspended: Bool, prefetch: Bool, _ action: @escaping (TimeInterval?) -> Void) {
    guard delivery == nil else { return }
    delivery = action
    // A view may disappear, be occluded or change displays after arming.
    // Coalesce work on a cached, hidden tab without waking the display.
    // A headless transport still uses the original 16 ms deadline.
    // Count the batch from the first delta. Starting the sleep only when
    // this task gets a turn would add any backlog on the main actor.
    var delay = suspended ? 100 : 16
    #if canImport(AppKit)
      self.prefetch = suspended ? nil : prefetch
      if !suspended {
        armDisplay()
        if ticket != nil { delay = 40 }
        else if view?.isHiddenOrHasHiddenAncestor == true { delay = 32 }
      }
    #endif
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(delay))
    fallback = Task(priority: suspended ? .utility : nil) { [weak self] in
      do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
      guard !Task.isCancelled else { return }
      self?.deliver()
    }
  }

  private func deliver(_ deadline: TimeInterval? = nil) {
    let action = delivery
    cancel()
    action?(deadline)
  }

  func cancel() {
    guard delivery != nil else { return }
    delivery = nil
    fallback?.cancel()
    fallback = nil
    #if canImport(AppKit)
      if let ticket { frames?.remove(ticket) }
      ticket = nil
      prefetch = nil
    #endif
  }
}

// All hidden tabs in a workspace share one 100 ms deadline. A selection,
// approval or final event can drain just its own tab before that deadline.
@MainActor final class BackgroundDeltas {
  private let timer = DeltaClock()
  private var waiting = [Int: () -> Void]()
  private var ticket = 0

  func schedule(_ action: @escaping () -> Void) -> Int {
    ticket &+= 1
    waiting[ticket] = action
    timer.schedule(suspended: true) { [weak self] _ in self?.flush() }
    return ticket
  }

  func cancel(_ ticket: Int) {
    waiting[ticket] = nil
    if waiting.isEmpty { timer.cancel() }
  }

  func flush() {
    timer.cancel()
    // A synchronous observer may cancel or reschedule a different tab.
    // Only consume tickets present when this batch began.
    for id in Array(waiting.keys) { waiting.removeValue(forKey: id)?() }
  }
}
