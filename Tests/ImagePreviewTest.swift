import SwiftUI

// Route events only through this invisible fixture. No activation, global
// event injection, document access, or use of the general pasteboard.
private final class PreviewWindow: NSWindow {
  override var isKeyWindow: Bool { true }
}

// NSEvent has a mouse-event initializer but none for trackpad magnification.
private final class Pinch: NSEvent {
  var point = NSPoint.zero
  var amount: CGFloat = 0
  var step: Phase = .began
  weak var owner: NSWindow?
  var number = 0
  let stamp = ProcessInfo.processInfo.systemUptime
  override var type: NSEvent.EventType { .magnify }
  override var modifierFlags: NSEvent.ModifierFlags { [] }
  override var window: NSWindow? { owner }
  override var windowNumber: Int { number }
  override var locationInWindow: NSPoint { point }
  override var phase: NSEvent.Phase { step }
  override var magnification: CGFloat { amount }
  override var timestamp: TimeInterval { stamp }
}

private struct Gallery: View {
  let photos: [NSImage]
  @State private var index = 0
  var body: some View {
    ImagePreview(image: photos[index], title: "预览 \(index)",
      previous: index == 1 ? { index = 0 } : nil,
      next: index == 0 ? { index = 1 } : nil).id(index)
  }
}

@main struct ImagePreviewTest {
  @MainActor static func main() {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    Task {
      do { try await run(); exit(0) }
      catch { print("FAIL", error); exit(1) }
    }
    app.run()
    exit(2)
  }

  @MainActor private static func run() async throws {
    let domain = "Tandem.PreviewTest." + UUID().uuidString
    let settings = UserDefaults(suiteName: domain)!
    defer { settings.removePersistentDomain(forName: domain) }
    let size = NSHostingView(rootView: ImagePreview(image: nil, title: "")).fittingSize
    let win = PreviewWindow(contentRect: NSRect(origin: .zero, size: size),
      styleMask: .borderless, backing: .buffered, defer: false)
    win.alphaValue = 0
    let width = Int(size.width - 72), height = Int(size.height - 130)
    func photo(_ x: CGFloat) -> NSImage {
      let pixels = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: pixels)
      NSColor.blue.setFill()
      NSRect(origin: .zero, size: pixels.size).fill()
      NSColor.red.setFill()
      NSRect(x: round(pixels.size.width * x) - 20, y: round(pixels.size.height * 0.61) - 20,
        width: 40, height: 40).fill()
      NSGraphicsContext.restoreGraphicsState()
      let picture = NSImage(size: pixels.size)
      picture.addRepresentation(pixels)
      return picture
    }
    let host = NSHostingView(rootView: Gallery(photos: [photo(0.34), photo(0.66)]).defaultAppStorage(settings))
    win.contentView = host
    win.setContentSize(size)
    win.orderFront(nil)
    defer { win.orderOut(nil) }

    // Measure the rendered marker in window points, independently of the
    // viewer's scroll geometry. The marker is 40 original pixels across.
    func capture(_ name: String) async throws -> (center: NSPoint, pixels: Int) {
      try await Task.sleep(for: .milliseconds(180))
      host.layoutSubtreeIfNeeded()
      return try autoreleasepool {
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
          throw Issue("Missing preview")
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let file = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(name + ".png")
        try bitmap.representation(using: .png, properties: [:])!.write(to: file)
        func red(_ x: Int, _ y: Int) -> Bool {
          guard x >= 0, x < bitmap.pixelsWide, y >= 0, y < bitmap.pixelsHigh,
            let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
          return c.redComponent - max(c.blueComponent, c.greenComponent) > 0.5
        }
        let scale = CGFloat(bitmap.pixelsWide) / host.bounds.width
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 8) {
          for x in stride(from: 0, to: bitmap.pixelsWide, by: 8) where red(x, y) {
            var left = x, right = x, top = y, bottom = y
            while red(left - 1, y) { left -= 1 }
            while red(right + 1, y) { right += 1 }
            while red(x, top - 1) { top -= 1 }
            while red(x, bottom + 1) { bottom += 1 }
            let center = NSPoint(x: CGFloat(left + right + 1) / (2 * scale),
              y: host.bounds.height - CGFloat(top + bottom + 1) / (2 * scale))
            print(name, "center", center, "width", right - left + 1)
            return (center, right - left + 1)
          }
        }
        throw Issue("Marker outside viewport in " + name)
      }
    }
    func mouse(_ type: NSEvent.EventType, _ point: NSPoint, count: Int = 1) {
      win.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber,
        context: nil, eventNumber: 0, clickCount: count, pressure: 1)!)
    }
    func doubleClick(_ point: NSPoint) {
      for count in 1...2 {
        mouse(.leftMouseDown, point, count: count)
        mouse(.leftMouseUp, point, count: count)
      }
    }
    func key(_ text: String, _ code: UInt16) {
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
        modifierFlags: code >= 123 ? [.function, .numericPad] : .command,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber,
        context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
      if !win.performKeyEquivalent(with: event) { win.sendEvent(event) }
    }
    func near(_ a: NSPoint, _ b: NSPoint) -> Bool {
      abs(a.x - b.x) <= 2 && abs(a.y - b.y) <= 2
    }

    let initial = try await capture("fit")
    doubleClick(initial.center)
    let zoomed = try await capture("double-click")
    guard near(zoomed.center, initial.center), abs(zoomed.pixels - initial.pixels * 2) <= 2 else {
      throw Issue("Double-click moved the focus")
    }
    let end = NSPoint(x: initial.center.x + 42, y: initial.center.y - 27)
    mouse(.leftMouseDown, initial.center)
    mouse(.leftMouseDragged, end)
    mouse(.leftMouseUp, end)
    let dragged = try await capture("drag")
    guard near(dragged.center, end) else { throw Issue("Drag lost its anchor") }
    doubleClick(end)
    let fit = try await capture("reset")
    guard near(fit.center, initial.center), fit.pixels == initial.pixels else { throw Issue("Reset lost fit") }

    for (phase, amount) in [(NSEvent.Phase.began, 0.0), (.changed, 0.15), (.changed, 0.3),
      (.changed, 0.4), (.ended, 0.0)] {
      let event = Pinch()
      event.owner = win
      event.number = win.windowNumber
      event.point = initial.center
      event.step = phase
      event.amount = amount
      win.sendEvent(event)
      try await Task.sleep(for: .milliseconds(16))
    }
    let pinched = try await capture("pinch")
    guard near(pinched.center, initial.center), pinched.pixels > initial.pixels * 3 / 2 else {
      throw Issue("Pinch moved the focus")
    }
    print("PASS double-click and trackpad focus, drag and reset")
    key("r", 15)
    let rotated = try await capture("rotated")
    guard rotated.center.x > size.width / 2, rotated.center.y > size.height / 2 else {
      throw Issue("Clockwise rotation failed")
    }
    key("=", 24)
    let enlarged = try await capture("enlarged")
    guard enlarged.pixels > rotated.pixels else { throw Issue("Shortcut zoom failed") }
    key("\u{F703}", 124)
    let second = try await capture("next")
    guard second.center.x > size.width / 2, second.pixels == initial.pixels else {
      throw Issue("Next image inherited the previous viewport")
    }
    key("\u{F702}", 123)
    let prior = try await capture("previous")
    guard near(prior.center, initial.center) else { throw Issue("Previous image changed") }
    key("1", 18)
    let actual = try await capture("actual")
    guard abs(actual.pixels - 40) <= 1 else { throw Issue("Incorrect pixel scale") }
    key("0", 29)
    let reset = try await capture("fitted")
    guard near(reset.center, initial.center), reset.pixels == initial.pixels else {
      throw Issue("Fit shortcut failed")
    }
    print("PASS rotation, zoom shortcuts, previous/next image, actual pixels and fit")
  }
}
