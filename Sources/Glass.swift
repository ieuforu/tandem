import SwiftUI

struct InterfaceMotion: DynamicProperty {
  @Environment(\.accessibilityReduceMotion) var reduced

  private func enter(_ seconds: Double) -> Animation? {
    reduced ? nil : .timingCurve(0.19, 1, 0.22, 1, duration: seconds)
  }
  var press: Animation? { reduced ? nil : .easeOut(duration: 0.08) }
  var feedback: Animation? { reduced ? nil : .easeOut(duration: 0.12) }
  var content: Animation? { enter(0.16) }
  // A new target inherits the spring's current velocity on a quick reversal.
  var panel: Animation? { reduced ? nil : .smooth(duration: 0.26) }

  func panelTransition(from edge: Edge) -> AnyTransition {
    reduced ? .identity : .move(edge: edge)
  }
  var movement: Animation? { reduced ? nil : .smooth(duration: 0.22) }

  var fade: AnyTransition { reduced ? .identity : .opacity.animation(feedback) }

  func slide(x: CGFloat = 0, y: CGFloat = 0) -> AnyTransition {
    reduced ? .identity : .offset(x: x, y: y).combined(with: .opacity)
  }

  var reveal: AnyTransition {
    reduced ? .identity : .asymmetric(
      insertion: slide(y: 5).animation(movement),
      removal: fade)
  }
}

// SwiftUI commits the new text width once. Move only the presentation of
// the centered reading column from its previous center to its new center.
// Widths are not animatable: dragging a divider must track the mouse exactly.
struct ReadingColumnShift: GeometryEffect {
  let sidebarWidth: CGFloat
  let inspectorWidth: CGFloat
  let column: CGFloat
  let target: AnimatablePair<CGFloat, CGFloat>
  var animatableData: AnimatablePair<CGFloat, CGFloat>

  init(sidebar: Bool, sidebarWidth: CGFloat, inspector: Bool, inspectorWidth: CGFloat, column: CGFloat) {
    self.sidebarWidth = sidebarWidth
    self.inspectorWidth = inspectorWidth
    self.column = column
    target = .init(sidebar ? 1 : 0, inspector ? 1 : 0)
    animatableData = target
  }

  func effectValue(size: CGSize) -> ProjectionTransform {
    let left = (animatableData.first - target.first) * sidebarWidth
    let right = (animatableData.second - target.second) * inspectorWidth
    // Keep the message and composer inside the viewport, even when a narrow
    // window changes from a docked inspector to an overlay mid-transition.
    let margin = max(0, (size.width - column) / 2 - 24)
    let shift = min(margin, max(-margin, (left - right) / 2))
    return ProjectionTransform(CGAffineTransform(translationX: shift, y: 0))
  }
}

// Animate the background alone so a hover never moves the hit target or label.
struct ControlHighlight<S: Shape>: ViewModifier {
  let shape: S
  var tint = Color.primary
  var selected = false
  @Environment(\.isEnabled) private var enabled
  @State private var hovered = false
  private var motion = InterfaceMotion()

  func body(content: Content) -> some View {
    let opacity = !enabled ? 0 : selected ? 0.13 : hovered ? 0.08 : 0
    content.background {
      shape.fill(tint.opacity(opacity))
        .animation(motion.feedback, value: opacity)
    }
    .onHover { hovered = $0 }
  }
}

enum SidebarStyle: String, CaseIterable {
  static let key = "Tandem.sidebarStyle"
  case attached, floating

  var title: String { self == .attached ? "贴边" : "悬浮" }
}

// Preserve explicit choices from the original "enhanced glass" toggle.
struct GlassMode: DynamicProperty {
  static let key = "Tandem.enhancedGlass"
  @AppStorage(Self.key) private var liquid = true
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.colorSchemeContrast) private var contrast

  var frosted: Binding<Bool> {
    Binding(get: { !liquid }, set: { liquid = !$0 })
  }

  var sidebarTintOpacity: Double { needsSolidBackground ? 1 : (liquid ? 0.26 : 0.58) }

  var needsSolidBackground: Bool { reduceTransparency || contrast == .increased }

  var active: Bool {
    if #available(macOS 26, *) { return liquid && !needsSolidBackground }
    return false
  }
}

private struct SidebarMaterial: NSViewRepresentable {
  func makeNSView(context: Context) -> NSVisualEffectView {
    let sidebar = NSVisualEffectView()
    sidebar.material = .sidebar
    sidebar.blendingMode = .behindWindow
    return sidebar
  }
  func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

// Let the system sidebar pick up the desktop. A light wash keeps text legible
// against saturated wallpaper without adding a second material.
struct SidebarBackground: View {
  @Environment(\.colorScheme) private var scheme
  private var glass = GlassMode()

  var body: some View {
    let tint = scheme == .dark
      ? Color(red: 0.155, green: 0.155, blue: 0.165)
      : Color(red: 0.922, green: 0.925, blue: 0.93)
    ZStack {
      if !glass.needsSolidBackground { SidebarMaterial() }
      tint.opacity(glass.sidebarTintOpacity)
    }.allowsHitTesting(false)
  }
}

// Replace only the background to preserve editor focus, selection and marked text.
// Never stack a standard material under Liquid Glass.
struct ChromeSurface<S: InsettableShape>: View {
  let shape: S
  let interactive: Bool
  private var glass = GlassMode()

  init(_ shape: S, interactive: Bool = false) {
    self.shape = shape
    self.interactive = interactive
  }

  var body: some View {
    if #available(macOS 26, *), glass.active {
      Color.clear.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
    } else {
      let solid = glass.needsSolidBackground
      shape.fill(solid ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor)) : AnyShapeStyle(.regularMaterial))
        .overlay(shape.strokeBorder(.primary.opacity(solid ? 0.40 : 0.13), lineWidth: solid ? 1 : 0.5))
        .shadow(color: .black.opacity(0.08), radius: 7, y: 2)
    }
  }
}

extension View {
  func chrome(_ radius: CGFloat) -> some View {
    background { ChromeSurface(RoundedRectangle(cornerRadius: radius, style: .continuous)) }
  }
}

// A hint belongs to the current window, even when its trigger lives in a
// clipped transcript row. Never create a second panel or take keyboard focus.
struct ControlHint: NSViewRepresentable {
  var text: String
  var shortcut: String?
  var reduced: Bool

  static func placement(anchor: CGRect, size: CGSize, in bounds: CGRect, flipped: Bool) -> CGRect? {
    let safe = bounds.insetBy(dx: 8, dy: 8)
    guard size.width <= safe.width, size.height <= safe.height else { return nil }
    let x = min(max(anchor.midX - size.width / 2, safe.minX), safe.maxX - size.width)
    let low = anchor.minY - 5 - size.height, high = anchor.maxY + 5
    for y in flipped ? [low, high] : [high, low] {
      let rect = CGRect(origin: CGPoint(x: x.rounded(), y: y.rounded()), size: size)
      if safe.contains(rect) { return rect }
    }
    return nil
  }

  private struct Bubble: View {
    let text: String
    let shortcut: String?
    var width: CGFloat?
    var body: some View {
      HStack(spacing: 9) {
        Text(verbatim: text).lineLimit(3)
        if let shortcut {
          Text(verbatim: shortcut).fontWeight(.medium).opacity(0.8).fixedSize()
        }
      }
      .frame(width: width)
      .font(.system(size: 12)).padding(.horizontal, 9).padding(.vertical, 5)
      .foregroundStyle(Color(nsColor: .windowBackgroundColor))
      .background(Color(nsColor: .labelColor), in: RoundedRectangle(cornerRadius: 7))
      .fixedSize(horizontal: false, vertical: true)
      .accessibilityHidden(true)
    }
  }

  private final class Overlay: NSHostingView<Bubble> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }

  final class Anchor: NSView {
    private var delay: Task<Void, Never>?
    private var monitor: Any?
    private var bubble: NSView?
    fileprivate var hint: ControlHint?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      dismiss()
      guard let window, window.isKeyWindow else { return }
      NotificationCenter.default.addObserver(self, selector: #selector(dismiss),
        name: NSWindow.didResignKeyNotification, object: window)
      NotificationCenter.default.addObserver(self, selector: #selector(dismiss),
        name: NSWindow.willStartLiveResizeNotification, object: window)
      monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]) {
        [weak self] event in
        self?.dismiss()
        return event
      }
      delay = Task { @MainActor [weak self] in
        do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
        self?.present()
      }
    }

    @objc func dismiss() {
      delay?.cancel()
      delay = nil
      if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
      NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
      NotificationCenter.default.removeObserver(self, name: NSWindow.willStartLiveResizeNotification, object: nil)
      bubble?.removeFromSuperview()
      bubble = nil
    }

    private func present() {
      guard let window, window.isKeyWindow, let host = window.contentView, let hint,
        !isHiddenOrHasHiddenAncestor, NSEvent.pressedMouseButtons == 0,
        bounds.intersection(visibleRect).contains(convert(window.mouseLocationOutsideOfEventStream, from: nil))
      else { dismiss(); return }
      let view = Overlay(rootView: Bubble(text: hint.text, shortcut: hint.shortcut))
      let limit = min(300, host.bounds.width - 16)
      guard limit > 18 else { dismiss(); return }
      if view.intrinsicContentSize.width > limit {
        view.rootView.width = limit - 18
      }
      let size = view.intrinsicContentSize
      view.sizingOptions = []
      guard let frame = ControlHint.placement(anchor: convert(bounds, to: host),
        size: size, in: host.bounds, flipped: host.isFlipped) else { dismiss(); return }
      view.frame = frame
      host.addSubview(view)
      bubble = view
      if !hint.reduced {
        view.alphaValue = 0
        NSAnimationContext.runAnimationGroup { context in
          context.duration = 0.12
          view.animator().alphaValue = 1
        }
      }
    }
  }

  func makeNSView(context: Context) -> Anchor {
    let anchor = Anchor()
    anchor.hint = self
    return anchor
  }
  func updateNSView(_ view: Anchor, context: Context) {
    if view.hint?.text != text || view.hint?.shortcut != shortcut { view.dismiss() }
    view.hint = self
  }
  static func dismantleNSView(_ view: Anchor, coordinator: ()) { view.dismiss() }
}

private struct HintTrigger: ViewModifier {
  let text: String
  let shortcut: String?
  @State private var inside = false
  @Environment(\.accessibilityReduceMotion) private var reduced

  func body(content: Content) -> some View {
    content.onHover { inside = $0 }.background {
      if inside {
        ControlHint(text: text, shortcut: shortcut, reduced: reduced)
          .allowsHitTesting(false).accessibilityHidden(true)
      }
    }
    .accessibilityHint(shortcut.map { text + "  " + $0 } ?? text)
    .onDisappear { inside = false }
  }
}

extension View {
  func controlHint(_ text: String, shortcut: String? = nil) -> some View {
    modifier(HintTrigger(text: text, shortcut: shortcut))
  }
}
