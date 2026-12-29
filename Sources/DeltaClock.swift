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

// One clock per chat. The visible transcript provides the clock source, not
// ownership of the text. NSView's link follows the window between displays.
@MainActor final class DeltaClock {
  private var fallback: Task<Void, Never>?
  private var delivery: ((Bool) -> Void)?
  weak private(set) var view: NSView?
  #if canImport(AppKit)
  // The run loop retains a display link even while paused. Never let its
  // target hold the owner, and invalidate on detach as well as destruction.
  private final class Tick: NSObject {
    weak var clock: DeltaClock?
    @MainActor @objc func fire(_ sender: CADisplayLink) {
      guard let clock, sender === clock.link, !sender.isPaused else { return }
      clock.deliver(onDisplay: true)
    }
  }

  private var link: CADisplayLink?
  private weak var lastScreen: NSScreen?
  private var nextPolicyCheck: CFTimeInterval = 0
  private var requestedRate = 0

  isolated deinit { link?.invalidate() }

  func bind(_ next: NSView?) {
    guard next !== view || (next == nil && link != nil) else { return }
    link?.invalidate()
    link = nil
    requestedRate = 0
    view = next
    // An already scheduled fallback still commits the pending batch if
    // the transcript goes away. Never publish during a SwiftUI view update.
    if delivery != nil { armDisplay() }
  }

  // Allocate the native source while waiting for the first answer. Creating
  // it on the first text delta can take most of an 8 ms frame on a cold link.
  func prepare() {
    guard link == nil, let view else { return }
    DispatchQueue.main.async { [weak self, weak view] in
      guard let self, let view, self.view === view, self.link == nil else { return }
      self.armDisplay()
    }
  }

  private func armDisplay() {
    guard let view, !view.isHiddenOrHasHiddenAncestor, let window = view.window,
      window.isVisible, !window.isMiniaturized, let screen = window.screen else { return }
    if link == nil {
      let target = Tick()
      target.clock = self
      let source = view.displayLink(target: target, selector: #selector(Tick.fire(_:)))
      source.isPaused = true
      link = source
      source.add(to: .main, forMode: .common)
    }
    let now = CACurrentMediaTime()
    if requestedRate == 0 || lastScreen !== screen || now >= nextPolicyCheck {
      nextPolicyCheck = now + 1
      lastScreen = screen
      let process = ProcessInfo.processInfo
      let rate = StreamRate.target(screen: screen.maximumFramesPerSecond,
        preference: UserDefaults.standard.integer(forKey: "Tandem.streamRate"),
        lowPower: process.isLowPowerModeEnabled, hot: process.thermalState.rawValue >= 2)
      if requestedRate != rate {
        let target = Float(rate)
        link?.preferredFrameRateRange = CAFrameRateRange(
          minimum: min(30, target), maximum: target, preferred: target)
        requestedRate = rate
      }
    }
    if delivery != nil { link?.isPaused = false }
  }
  #else
  func bind(_ next: NSView?) { view = next }
  func prepare() {}
  #endif

  // Only pace text while the user is following the visible answer. A timer
  // fallback, a hidden page or a reader scrolling up always drains at once.
  var visibleRate: Int {
    #if canImport(AppKit)
      guard requestedRate > 0, let view, !view.isHiddenOrHasHiddenAncestor,
        let window = view.window, !window.inLiveResize, window.occlusionState.contains(.visible),
        !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return 0 }
      if let scroll = view as? NSScrollView, let document = scroll.documentView,
        document.bounds.maxY - scroll.documentVisibleRect.maxY > 3 { return 0 }
      return requestedRate
    #else
      return 0
    #endif
  }

  func schedule(suspended: Bool, _ action: @escaping (Bool) -> Void) {
    guard delivery == nil else { return }
    delivery = action
    // A view may disappear, be occluded or change displays after arming.
    // Coalesce work on a cached, hidden tab without waking the display.
    // A headless transport still uses the original 16 ms deadline.
    // Count the batch from the first delta. Starting the sleep only when
    // this task gets a turn would add any backlog on the main actor.
    var delay = suspended ? 100 : 16
    #if canImport(AppKit)
      if !suspended {
        armDisplay()
        if link?.isPaused == false { delay = 40 }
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

  private func deliver(onDisplay: Bool = false) {
    let action = delivery
    cancel()
    action?(onDisplay)
  }

  func cancel() {
    guard delivery != nil else { return }
    delivery = nil
    fallback?.cancel()
    fallback = nil
    #if canImport(AppKit)
      link?.isPaused = true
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
