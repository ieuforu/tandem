import AppKit

@main struct VersionTest {
  @MainActor static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let updates = TandemUpdater()
    let first = CommandLine.arguments[1], second = CommandLine.arguments[2]
    let build = updates.buildLabel
    for (name, expected) in [("First", first), ("Dirty", first + "+"), ("Second", second)] {
      guard let handle = dlopen("./" + name + ".dylib", RTLD_LOCAL | RTLD_NOW) else {
        preconditionFailure(String(cString: dlerror()))
      }
      updates.didLoadInterface(handle)
      precondition(updates.uiRevision == expected && updates.buildLabel == build)
      let credits = updates.aboutOptions[.credits] as? NSAttributedString
      precondition(credits?.string == updates.revisionLabel && updates.displayVersion.hasSuffix(expected))
    }
    precondition(!NSApp.windows.contains(where: \.isVisible))
    print("PASS About and settings follow the loaded module, including uncommitted edits")
  }
}
