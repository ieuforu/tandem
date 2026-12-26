import AppKit

@main struct UpdateTest {
  static func reject(_ run: () throws -> Void) {
    do { try run(); preconditionFailure("accepted invalid update") } catch {}
  }
  static func main() throws {
    let args = CommandLine.arguments
    let fm = FileManager.default
    let root = URL(fileURLWithPath: args[1]).resolvingSymlinksInPath()
    let src = URL(fileURLWithPath: args[2])
    let current = Int(try UpdateFeed.metadata(src)["CFBundleVersion"] as! String)!
    let sha = String(repeating: "a", count: 40)
    let run = """
    {"workflow_runs":[{"id":123,"head_sha":"\(sha)","event":"push","head_branch":"main","conclusion":"success","head_repository":{"full_name":"ieuforu/tandem"}}]}
    """
    let chosen = try UpdateFeed.source(Data(run.utf8))
    precondition(chosen.id == 123)
    for text in ["main", "ieuforu/tandem", "push", "success"] {
      reject { _ = try UpdateFeed.source(Data(run.replacingOccurrences(of: text, with: "other").utf8)) }
    }
    let zip = root.appendingPathComponent("outer.zip")
    let size = try zip.resourceValues(forKeys: [.fileSizeKey]).fileSize!
    let json = """
    {"artifacts":[{"name":"Tandem-macOS","id":456,"size_in_bytes":\(size),"expired":false,"digest":"sha256:\(try UpdateFeed.hash(zip))"}]}
    """
    let info = try UpdateFeed.artifact(Data(json.utf8))
    reject { _ = try UpdateFeed.artifact(Data(json.replacingOccurrences(of: "false", with: "true").utf8)) }
    let bad = UpdateFeed.Artifact(id: 456, size_in_bytes: size, name: "Tandem-macOS", digest: nil, expired: false)
    reject { _ = try UpdateFeed.prepare(zip, info: bad, in: root, current: current - 1) }
    let check = root.appendingPathComponent("same")
    try fm.createDirectory(at: check, withIntermediateDirectories: false)
    let same = try UpdateFeed.prepare(zip, info: info, in: check, current: current)
    precondition(same == nil)
    guard let item = try UpdateFeed.prepare(zip, info: info, in: root, current: current - 1) else {
      preconditionFailure("missed new build")
    }
    let target = root.appendingPathComponent("Installed.app")
    try fm.copyItem(at: src, to: target)
    let plist = target.appendingPathComponent("Contents/Info.plist")
    var meta = try UpdateFeed.metadata(target)
    meta["CFBundleVersion"] = String(current - 1)
    try PropertyListSerialization.data(fromPropertyList: meta, format: .xml, options: 0).write(to: plist)
    reject { try UpdateFeed.swap(item, into: target, current: current) }
    try UpdateFeed.swap(item, into: target, current: current - 1)
    let live = try UpdateFeed.metadata(target)
    let old = try UpdateFeed.metadata(item.app)
    precondition(live["CFBundleVersion"] as? String == String(current))
    precondition(old["CFBundleVersion"] as? String == String(current - 1))
    try UpdateFeed.command("/usr/bin/codesign", ["--verify", "--strict", target.path])
    print("PASS update source, digest, replay rejection, package, signed atomic swap and rollback copy")
  }
}
