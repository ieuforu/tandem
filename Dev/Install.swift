import AppKit
import CoreServices
import Darwin

let fm = FileManager.default
let source = URL(fileURLWithPath: CommandLine.arguments[1])
let dest = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Tandem.app")
let identifier = "local.tandem.viewer"
guard Bundle(url: source)?.bundleIdentifier == identifier else {
  print("安装源不是 Tandem 主应用，已取消更新")
  exit(1)
}
// Reject a partial build before swapping it into the registered application.
func hasIcon(_ url: URL) -> Bool {
  guard let name = Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleIconFile") as? String,
    !name.isEmpty, let icon = NSImage(contentsOf: url.appendingPathComponent("Contents/Resources/" + name))
  else { return false }
  return icon.isValid
}
guard hasIcon(source) else {
  print("Tandem 缺少可用的应用图标，已取消更新")
  exit(1)
}
let lock = open(
  dest.deletingLastPathComponent().appendingPathComponent(".tandem-update.lock").path,
  O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
guard lock >= 0 else {
  perror("open update lock")
  exit(1)
}
guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
  perror("update lock")
  exit(1)
}
let exists = fm.fileExists(atPath: dest.path)
if exists && Bundle(url: dest)?.bundleIdentifier != identifier {
  fatalError("目标并非 Tandem")
}
let active = [identifier, "local.tandem.development"].flatMap {
  NSRunningApplication.runningApplications(withBundleIdentifier: $0)
}
let deferred = CommandLine.arguments.contains("--defer")
if !deferred {
  for app in active { app.terminate() }
  for _ in 0..<1200 where active.contains(where: { !$0.isTerminated }) {
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
  }
  guard active.allSatisfy({ $0.isTerminated }) else {
    print("原窗口仍在使用，取消替换")
    exit(2)
  }
}
if exists {
  guard
    renamex_np(
      source.appendingPathComponent("Contents").path, dest.appendingPathComponent("Contents").path,
      UInt32(RENAME_SWAP)) == 0
  else {
    perror("swap")
    exit(3)
  }
} else {
  try fm.moveItem(at: source, to: dest)
}
// A deferred swap never calls open. Refresh the installed URL in both paths
// so a notification brings forward the same bundle that received its click.
let status = LSRegisterURL(dest as CFURL, true)
if status != noErr {
  print("Tandem 已写入磁盘，更新系统启动注册失败（\(status)）")
} else if let resolved = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) {
  if resolved.resolvingSymlinksInPath().path != dest.resolvingSymlinksInPath().path {
    print("系统通知仍可能打开其他副本（\(resolved.path)）")
  }
} else {
  print("未能确认系统通知打开的应用路径")
}
for copy in NSWorkspace.shared.urlsForApplications(withBundleIdentifier: identifier)
where copy.resolvingSymlinksInPath() != dest.resolvingSymlinksInPath() && !hasIcon(copy) {
  print("发现缺少图标的同标识应用副本，系统通知可能显示占位图（\(copy.path)）")
}
if deferred {
  print("Updated on disk")
  exit(0)
}
let launch = Process()
launch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
launch.arguments = [dest.path]
try launch.run()
launch.waitUntilExit()
exit(launch.terminationStatus)
