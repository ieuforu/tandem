import AppKit
import QuartzCore

// Isolate the display-link guard timer by simulating a display that cannot
// tick. Forward real display ticks through the production target otherwise.
@MainActor private final class Probe: NSView {
  weak var source: CADisplayLink?
  var receiver: NSObject?
  var callback: Selector?
  var ticks = 0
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
    guard let receiver, let callback, !stalled else { return }
    ticks += 1
    receiver.perform(callback, with: sender)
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
    chat.running = true
    chat.lines = [Line(id: "t/live", kind: .agent, text: "")]
    func append(_ text: String) {
      chat.event("item/agentMessage/delta", ["threadId": "demo", "turnId": "t",
        "itemId": "live", "delta": text], nil)
    }

    chat.setStreamingView(view)
    try await Task.sleep(for: .milliseconds(65))
    precondition(view.creations == 1 && view.source?.isPaused == true && view.ticks == 0)
    let main = CGMainDisplayID()
    let asleep = CGDisplayIsAsleep(main) != 0 || CGDisplayIsActive(main) == 0
    for _ in 0..<10 {
      for _ in 0..<100 { append("字") }
      if asleep {
        // A sleeping panel cannot emit vsync. Exercise the same selector with
        // its registered display link and label this run as synthetic.
        guard let link = view.source, !link.isPaused else { exit(2) }
        view.tick(link)
      }
      try await Task.sleep(for: .milliseconds(65))
    }
    let ticks = view.ticks
    print(asleep ? "SYNTHETIC (display asleep)" : "LIVE", "ticks", ticks,
      "display links", view.creations)
    precondition(chat.lines.last?.text.count == 1_000 && chat.revision == 11)
    precondition(ticks > 0 && view.creations == 1 && view.source?.isPaused == true)
    try await Task.sleep(for: .milliseconds(60))
    precondition(view.ticks == ticks)
    print("PASS callback, coalesced 1000 deltas, idle pause")

    view.stalled = true
    append("A")
    try await Task.sleep(for: .milliseconds(75))
    precondition(chat.lines.last?.text.hasSuffix("A") == true && view.source?.isPaused == true)
    append("B")
    chat.clearStreamingView(view)
    try await Task.sleep(for: .milliseconds(75))
    precondition(chat.lines.last?.text.hasSuffix("AB") == true)
    view.isHidden = true
    chat.setStreamingView(view)
    append("C")
    try await Task.sleep(for: .milliseconds(60))
    precondition(view.creations == 1 && chat.lines.last?.text.hasSuffix("ABC") == true)
    print("PASS stalled display, detach mid-flush, hidden view")

    view.stalled = false
    view.isHidden = false
    chat.clearStreamingView(NSView())
    append("D")
    chat.flushText()
    precondition(view.creations == 2 && chat.lines.last?.text.hasSuffix("ABCD") == true)
    append("E")
    chat.finish()
    let revision = chat.revision
    try await Task.sleep(for: .milliseconds(100))
    precondition(chat.revision == revision && chat.lines.last?.text.hasSuffix("ABCDE") == true)
    chat.close()
    print("PASS rebind, manual flush, terminal delivery, stale callback cancellation")
  }
}
