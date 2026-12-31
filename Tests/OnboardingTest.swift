import SwiftUI

@main struct OnboardingTest {
  @MainActor static func main() async throws {
    let root = URL(fileURLWithPath: CommandLine.arguments[1])
    let file = root.appendingPathComponent("workspace.plist")
    let domain = "local.tandem.onboarding-test." + UUID().uuidString
    let prefs = UserDefaults(suiteName: domain)!
    defer { prefs.removePersistentDomain(forName: domain) }
    precondition(FirstRun.shouldPresent(storage: file, defaults: prefs))
    prefs.set(true, forKey: FirstRun.finished)
    precondition(!FirstRun.shouldPresent(storage: file, defaults: prefs))
    prefs.removeObject(forKey: FirstRun.finished)
    try Data().write(to: file)
    precondition(!FirstRun.shouldPresent(storage: file, defaults: prefs))
    try FileManager.default.removeItem(at: file)
    precondition(!FirstRun.shouldPresent(storage: file, defaults: prefs))

    let path = root.appendingPathComponent("项目 with spaces").path
    let fs = FileManager.default
    try fs.createDirectory(atPath: path, withIntermediateDirectories: true)
    var project = FirstRun.Project(path, defaults: prefs)
    precondition(project.mode == .readOnly)
    project.mode = .workspace
    precondition(FirstRun.directory(prefs) == NSHomeDirectory() && FirstRun.Project(path, defaults: prefs).mode == .readOnly)
    precondition(project.save(defaults: prefs) && FirstRun.directory(prefs) == path && FirstRun.Project(path, defaults: prefs).mode == .workspace)
    project.mode = .fullAccess
    precondition(!project.save(defaults: prefs)) // stale policy
    project = FirstRun.Project(path, defaults: prefs)
    project.mode = .fullAccess
    try fs.moveItem(atPath: path, toPath: path + ".old")
    try fs.createDirectory(atPath: path, withIntermediateDirectories: true)
    precondition(!project.save(defaults: prefs) && FirstRun.Project(path, defaults: prefs).mode == .readOnly)
    precondition(RecentStore.Login(["account": ["type": "chatgpt"]]) == .chatGPT)
    precondition(RecentStore.Login(["account": ["type": "apiKey"]]) == .apiKey)
    precondition(RecentStore.Login(["account": NSNull()]) == .signedOut)
    precondition(RecentStore.Login(["requiresOpenaiAuth": false]) == .notRequired)
    precondition(RecentStore.Login(["userId": "test"]) == .other)
    print("PASS first run, migration, skip, staged defaults, directory replacement and login methods")

    _ = NSApplication.shared
    NSApp.applicationIconImage = NSImage(contentsOfFile: "Assets/Tandem.icns")!
    let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
    let store = RecentStore()
    store.failure = "索引连接失败，点击重试"
    for appearance in [NSAppearance.Name.aqua, .darkAqua] {
      window.appearance = NSAppearance(named: appearance)
      store.alertsAllowed = appearance == .darkAqua
      for step in Onboarding.Step.allCases {
        let view = NSHostingView(rootView: Onboarding(store: store, step: step).background(.background))
        view.setFrameSize(view.fittingSize)
        window.setContentSize(view.frame.size)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(350))
        view.layoutSubtreeIfNeeded()
        precondition(!window.isVisible && !window.isKeyWindow)
        precondition(view.bounds.width <= 540 && view.bounds.width >= 450 && view.bounds.height < 460)
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { fatalError() }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent("\(appearance.rawValue)-\(step).png"))
        window.contentView = nil
      }
    }
    print("PASS three offscreen layouts in light and dark mode")
  }
}
