import AppKit
import Combine
import QuartzCore

// Isolate the display-link guard timer by simulating a display that cannot
// tick. Forward real display ticks through the production target otherwise.
@MainActor private final class Probe: NSView {
  weak var source: CADisplayLink?
  weak var chat: Chat?
  var receiver: NSObject?
  var callback: Selector?
  var automaticTicks = 0, automaticCommits = 0, manualCommits = 0
  var stalled = false
  var creations = 0
  override func displayLink(target: Any, selector: Selector) -> CADisplayLink {
    let link = super.displayLink(target: self, selector: #selector(tick(_:)))
    receiver = target as? NSObject
    callback = selector
    source = link
    creations += 1
    return link
  }

  @objc func tick(_ sender: CADisplayLink) {
    automaticTicks += 1
    if !stalled && forward(sender) { automaticCommits += 1 }
  }

  func simulate(_ sender: CADisplayLink) {
    precondition(!sender.isPaused)
    let delivered = forward(sender)
    precondition(delivered, "manual selector did not flush the batch")
    manualCommits += 1
  }

  // A callback is evidence of delivery only if the production selector
  // actually publishes the pending text before the fallback timer does.
  private func forward(_ sender: CADisplayLink) -> Bool {
    guard let receiver, let callback, let chat else { return false }
    let before = chat.revision
    receiver.perform(callback, with: sender)
    return chat.revision == before + 1
  }
}

@main struct FrameClockTest {
  @MainActor static func main() {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    Task { @MainActor in
      do { try await check() } catch { print(error); exit(1) }
      exit(0)
    }
    app.run()
  }
  @MainActor static func check() async throws {
    precondition(StreamRate.target(screen: 120, preference: 0, lowPower: false, hot: false) == 120)
    precondition(StreamRate.target(screen: 144, preference: 0, lowPower: false, hot: false) == 120)
    precondition(StreamRate.target(screen: 120, preference: 60, lowPower: false, hot: false) == 60)
    precondition(StreamRate.target(screen: 60, preference: 0, lowPower: false, hot: false) == 60)
    precondition(StreamRate.target(screen: 120, preference: 0, lowPower: true, hot: false) == 30)
    precondition(StreamRate.target(screen: 120, preference: 0, lowPower: false, hot: true) == 30)
    precondition(StreamRate.target(screen: 0, preference: 0, lowPower: false, hot: false) == 60)
    print("PASS 120 Hz policy, screen caps, user preference and energy fallback")
    let window = NSWindow(contentRect: NSRect(x: 70, y: 70, width: 8, height: 8),
      styleMask: .borderless, backing: .buffered, defer: false)
    window.backgroundColor = .clear
    window.hasShadow = false
    window.isOpaque = false
    window.ignoresMouseEvents = true
    let view = Probe(frame: NSRect(x: 0, y: 0, width: 8, height: 8))
    window.contentView = view
    window.orderFront(nil)
    defer { window.orderOut(nil) }
    try await Task.sleep(for: .milliseconds(120))
    let chat = Chat(.codex, Session(id: "demo", title: "demo", cwd: "/tmp"), "/tmp")
    view.chat = chat
    chat.running = true
    chat.lines = [Line(id: "t/live", kind: .agent, text: "")]
    func append(_ text: String) {
      chat.event("item/agentMessage/delta", ["threadId": "demo", "turnId": "t",
        "itemId": "live", "delta": text], nil)
    }

    var broad = 0, local = 0
    let allChanges = chat.objectWillChange.sink { broad += 1 }
    let timelineChanges = chat.transcript.objectWillChange.sink { local += 1 }
    defer { allChanges.cancel(); timelineChanges.cancel() }
    func displayID() -> CGDirectDisplayID? {
      (window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
    let initialDisplay = displayID()
    func unavailable() -> String? {
      guard let id = displayID(), id == initialDisplay else { return "no stable window display" }
      if CGDisplayIsAsleep(id) != 0 { return "display asleep" }
      if CGDisplayIsActive(id) == 0 { return "inactive display" }
      guard window.isVisible, !window.isMiniaturized, window.alphaValue > 0,
        window.occlusionState.contains(.visible), !view.isHiddenOrHasHiddenAncestor
      else { return "window not visible" }
      return nil
    }
    var unverified = unavailable()
    chat.setStreamingView(view)
    try await Task.sleep(for: .milliseconds(65))
    let canArm = window.isVisible && !window.isMiniaturized && window.screen != nil
    if canArm { precondition(view.creations == 1 && view.source?.isPaused == true) }
    precondition(view.automaticTicks == 0)
    for i in 0..<10 {
      unverified = unverified ?? unavailable()
      for _ in 0..<100 { append("字") }
      // If no native callback delivered the first nine batches, still exercise
      // the selector on the final batch without counting it as a display tick.
      if let link = view.source, unverified != nil || (i == 9 && view.automaticCommits == 0) {
        view.simulate(link)
      }
      try await Task.sleep(for: .milliseconds(65))
      unverified = unverified ?? unavailable()
      precondition(chat.revision == i + 2)
    }
    if let source = view.source, let screen = window.screen {
      let range = source.preferredFrameRateRange
      precondition(range.maximum <= Float(max(60, screen.maximumFramesPerSecond)) && range.maximum <= 120)
      print("requested stream Hz", range.preferred ?? range.maximum, "display maximum", screen.maximumFramesPerSecond)
    }
    let ticks = view.automaticTicks
    let fallback = 10 - view.automaticCommits - view.manualCommits
    precondition(fallback >= 0)
    print("automatic ticks", ticks, "automatic commits", view.automaticCommits,
      "manual commits", view.manualCommits, "timer commits", fallback, "display links", view.creations)
    if view.manualCommits > 0 { print("SYNTHETIC selector delivery", view.manualCommits, "of 10 batches") }
    if let reason = unverified {
      print("LIVE UNVERIFIED (\(reason))")
    } else if view.automaticCommits == 0 {
      print("LIVE UNVERIFIED (no automatic display-link delivery)")
    } else {
      print("LIVE automatic display-link delivery", view.automaticCommits, "of 10 batches")
    }
    precondition(chat.lines.last?.text.count == 1_000 && chat.revision == 11)
    if canArm { precondition(view.creations == 1 && view.source?.isPaused == true) }
    try await Task.sleep(for: .milliseconds(60))
    precondition(view.automaticTicks == ticks)
    print("model notifications", broad, "transcript notifications", local)
    precondition(broad == 0 && local == 10)
    chat.lines.append(Line(id: "t/second", kind: .agent, text: ""))
    precondition(broad == 1 && local == 11)
    chat.lines.removeLast()
    precondition(broad == 2 && local == 12)
    print("PASS coalesced 1000 deltas, isolated text updates and structural changes")

    view.stalled = true
    // A simulated first tick leaves the unpainted suffix in the normal
    // pending queue. An explicit flush must not wait for another refresh.
    let prefix = chat.lines.last!.text
    let burst = String(repeating: "写👩🏽‍💻e\u{301}\r\n", count: 100)
    append(burst)
    if let source = view.source, !source.isPaused {
      view.simulate(source)
      let partial = chat.lines.last!.text
      precondition(partial != prefix && (prefix + burst).hasPrefix(partial))
      if unavailable() == nil, source.preferredFrameRateRange.maximum >= 30,
        !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        precondition(partial.count < prefix.count + burst.count)
      }
    }
    append("追加")
    chat.flushText()
    precondition(SourceText.identical(chat.lines.last!.text, prefix + burst + "追加"))
    precondition(view.source?.isPaused != false)
    print("PASS display burst drains outstanding graphemes and interleaved bytes on flush")
    append("A")
    let links = view.creations
    if canArm { precondition(view.source?.isPaused == false) }
    try await Task.sleep(for: .milliseconds(75))
    precondition(chat.lines.last?.text.hasSuffix("A") == true)
    if canArm { precondition(view.source?.isPaused == true) }
    append("B")
    chat.clearStreamingView(view)
    try await Task.sleep(for: .milliseconds(75))
    precondition(chat.lines.last?.text.hasSuffix("AB") == true)
    view.isHidden = true
    chat.setStreamingView(view)
    append("C")
    try await Task.sleep(for: .milliseconds(60))
    precondition(view.creations == links && chat.lines.last?.text.hasSuffix("ABC") == true)
    print("PASS timer fallback, detach mid-flush, hidden view")

    view.stalled = false
    view.isHidden = false
    chat.clearStreamingView(NSView())
    append("D")
    chat.flushText()
    if canArm { precondition(view.creations == 2) }
    precondition(chat.lines.last?.text.hasSuffix("ABCD") == true)
    append("E")
    chat.finish()
    let revision = chat.revision
    try await Task.sleep(for: .milliseconds(100))
    precondition(chat.revision == revision && chat.lines.last?.text.hasSuffix("ABCDE") == true)
    chat.close()
    if canArm { print("PASS link creation, idle pause, stalled delivery and rebind") }
    print("PASS manual flush, terminal delivery, stale callback cancellation")
  }
}
