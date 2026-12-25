import AppKit
import Darwin

let fm = FileManager.default
let source = URL(fileURLWithPath: CommandLine.arguments[1])
let dest = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Tandem.app")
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
if exists && Bundle(url: dest)?.bundleIdentifier != "local.tandem.viewer" {
  fatalError("目标并非 Tandem")
}
let active = ["local.tandem.viewer", "local.tandem.development"].flatMap {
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
