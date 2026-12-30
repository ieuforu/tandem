import Darwin
import Foundation

// Run from the repository root. Keep a dirty working tree distinguishable
// from the commit, and allow builds from a source archive without .git.
func git(_ arguments: String...) -> String? {
  let process = Process(), output = Pipe()
  process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
  process.arguments = arguments
  process.standardOutput = output
  process.standardError = FileHandle.nullDevice
  do { try process.run() } catch { return nil }
  let data = output.fileHandleForReading.readDataToEndOfFile()
  process.waitUntilExit()
  guard process.terminationStatus == 0 else { return nil }
  return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}

func revision() -> String {
  guard let sha = git("rev-parse", "--short=7", "HEAD"),
    sha.count >= 7, sha.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
    let status = git("status", "--porcelain", "--", "Sources", "Dev", "Assets", "RustCore", "build.sh", "dev.sh")
  else { return "unknown" }
  return sha + (status.isEmpty ? "" : "+")
}

enum Failure: Error { case counter, plist }

func nextBuild(preview: Bool) throws -> Int {
  let floor = 23 // Last fixed development build.
  let env = ProcessInfo.processInfo.environment
  // Fresh CI checkouts have no local history. The update feed compares
  // integer builds from the same macOS workflow, including same-day runs.
  if env["GITHUB_ACTIONS"] == "true", let run = Int(env["GITHUB_RUN_NUMBER"] ?? ""), run > 0 {
    return floor + run
  }
  let dir = URL(fileURLWithPath: ".live", isDirectory: true)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  // A separate lock survives the atomic replacement of the counter file.
  let lock = open(dir.appendingPathComponent("build.lock").path, O_WRONLY | O_CREAT | O_EXLOCK | O_CLOEXEC, 0o600)
  guard lock >= 0 else { throw Failure.counter }
  defer { close(lock) }
  let file = dir.appendingPathComponent("build-number")
  var previous = floor
  if FileManager.default.fileExists(atPath: file.path) {
    let value = try String(contentsOf: file, encoding: .utf8)
    guard let n = Int(value), n >= 0 && n < Int.max else { throw Failure.counter }
    previous = max(previous, n)
  }
  let installed = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Applications/Tandem.app/Contents/Info.plist")
  if let data = try? Data(contentsOf: installed),
    let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
    let number = info["CFBundleVersion"] as? String, let n = Int(number), n < Int.max {
    previous = max(previous, n)
  }
  let next = previous + 1
  if !preview { try String(next).write(to: file, atomically: true, encoding: .utf8) }
  return next
}

let target = URL(fileURLWithPath: CommandLine.arguments[1])
let commit = revision()
if target.pathExtension == "swift" {
  // Store the revision in the actual module. HEAD can move between compiling,
  // loading and opening About, and an unsuccessful reload must leave it intact.
  let source = """
    @_cdecl("tandem_ui_revision")
    public func tandemUIRevision() -> UnsafePointer<UInt8> {
      let revision: StaticString = "\(commit)"
      return revision.utf8Start
    }
    """
  try source.write(to: target, atomically: true, encoding: .utf8)
} else {
  let data = try Data(contentsOf: target)
  guard var info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
    throw Failure.plist
  }
  let date = DateFormatter()
  date.locale = Locale(identifier: "en_US_POSIX")
  date.calendar = Calendar(identifier: .gregorian)
  date.timeZone = TimeZone(identifier: "Asia/Shanghai")
  date.dateFormat = "yyyy.MM.dd"
  info["CFBundleShortVersionString"] = date.string(from: Date())
  info["CFBundleVersion"] = String(try nextBuild(preview: info["CFBundleIdentifier"] as? String == "local.tandem.preview"))
  info["TandemRevision"] = commit
  try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: target, options: .atomic)
}
