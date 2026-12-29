import SwiftUI

struct InterfaceMotion: DynamicProperty {
  @Environment(\.accessibilityReduceMotion) var reduced

  var feedback: Animation? { reduced ? nil : .easeOut(duration: 0.12) }
  var movement: Animation? { reduced ? nil : .smooth(duration: 0.20) }

  var fade: AnyTransition { reduced ? .identity : .opacity.animation(feedback) }

  var reveal: AnyTransition {
    reduced ? .identity : .asymmetric(
      insertion: .offset(y: 5).combined(with: .opacity).animation(movement),
      removal: fade)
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

// Keep the full-height sidebar neutral even over a strongly colored desktop.
// The floating panel and toolbar controls retain their own glass preference.
struct SidebarBackground: View {
  @Environment(\.colorScheme) private var scheme
  private var glass = GlassMode()

  var body: some View {
    let tint = scheme == .dark
      ? Color(red: 0.155, green: 0.155, blue: 0.165)
      : Color(red: 0.922, green: 0.925, blue: 0.93)
    ZStack {
      if !glass.needsSolidBackground { SidebarMaterial() }
      tint.opacity(glass.needsSolidBackground ? 1 : 0.82)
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
