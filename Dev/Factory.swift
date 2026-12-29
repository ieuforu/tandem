import Combine
import SwiftUI

@testable import TandemCore

#if LEGACY_SETTINGS
// Hosts built before the settings redesign own the preferences window.
// Reuse that same window, including when the host reinstalls its old content.
@MainActor private final class LivePreferences {
  let model: Model
  let sampler = SessionSampler()
  let updates = TandemUpdater()
  weak var workspace: NSView?
  weak var content: NSView?
  private var observation: AnyCancellable?
  var page = PreferencesPane.Page.general


  private let compaction: ContextCompaction
  init(_ model: Model) {
    self.model = model
    compaction = ContextCompaction(model)
  }

  func attach(_ panel: NSWindow) {
    guard panel.title == "Tandem 设置", panel.contentView !== content else { return }
    observation = nil
    defer { page = .general }
    for (i, accessory) in panel.titlebarAccessoryViewControllers.enumerated().reversed()
      where accessory.view.identifier?.rawValue == "Tandem.live.glass" {
      panel.removeTitlebarAccessoryViewController(at: i)
    }
    if !panel.styleMask.contains(.fullSizeContentView) {
      PreferencesPane.configure(panel)
      if panel.frame.width <= 700, panel.frame.height < 600 {
        panel.setContentSize(NSSize(width: 740, height: 680))
        panel.center()
      }
    }
    let view = NSHostingView(rootView: PreferencesPane(page: page, updates: updates,
      sampler: sampler, model: model) { [weak self, weak panel] in
        guard let self, let window = workspace?.window else { return }
        panel?.orderOut(nil)
        window.makeKeyAndOrderFront(nil)
        sampler.start(window) { [weak panel] in
          if NSApp.isActive { panel?.makeKeyAndOrderFront(nil) }
        }
      })
    content = view
    panel.contentView = view
    observation = NotificationCenter.default.publisher(for: NSWindow.didUpdateNotification, object: panel)
      .sink { [weak self, weak panel] _ in
        if let self, workspace?.window != nil, let panel, panel.isVisible { attach(panel) }
      }
  }
}
#endif

@MainActor @_cdecl("tandem_create_view")
public func makeView(_ raw: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
  let model = Unmanaged<Model>.fromOpaque(raw).takeUnretainedValue()
  #if !LEGACY_PROJECT_TABS && !LEGACY_WORKSPACE
    // The running host owns these shortcuts across UI swaps. Update only
    // the original bindings and preserve any custom user equivalents.
    for menu in NSApp.mainMenu?.items.compactMap(\.submenu) ?? [] {
      for item in menu.items where item.keyEquivalentModifierMask == [.command, .shift] {
        guard let command = item.representedObject as? Model.Command,
          case .adjacentTab(let forward) = command, item.keyEquivalent == (forward ? "]" : "[") else { continue }
        item.keyEquivalent = forward ? "}" : "{"
      }
    }
  #endif
  #if LEGACY_SETTINGS
    let preferences = LivePreferences(model)
    let workspace = Desk(model: model)
      .onReceive(NotificationCenter.default.publisher(for: NSMenu.willSendActionNotification)) {
        let item = $0.userInfo?["MenuItem"] as? NSMenuItem
        preferences.page = item?.title == preferences.updates.menuTitle ? .updates : .general
      }
      .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) {
        if preferences.workspace?.window != nil, let panel = $0.object as? NSWindow { preferences.attach(panel) }
      }
    let view: NSView = NSHostingView(rootView: workspace)
    preferences.workspace = view
    for panel in NSApp.windows where panel.isVisible { preferences.attach(panel) }
  #else
    let view: NSView = NSHostingView(rootView: Desk(model: model))
  #endif
  return Unmanaged.passRetained(view).toOpaque()
}
