import SwiftUI

@testable import TandemCore

@MainActor @_cdecl("tandem_create_view")
public func makeView(_ raw: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
  let model = Unmanaged<Model>.fromOpaque(raw).takeUnretainedValue()
  let view: NSView = NSHostingView(rootView: Desk(model: model))
  return Unmanaged.passRetained(view).toOpaque()
}
