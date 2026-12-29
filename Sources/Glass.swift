import SwiftUI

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
