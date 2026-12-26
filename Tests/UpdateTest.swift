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
    typealias Row = [String: Any]
    let sha = String(repeating: "a", count: 40)
    func run(_ id: Int, _ changes: Row = [:]) -> Row {
      let repository: Row = ["id": 42, "full_name": "ieuforu/tandem"]
      let row: Row = ["id": id, "run_number": id, "head_sha": sha, "path": ".github/workflows/macos.yml",
        "event": "workflow_dispatch", "head_branch": "main", "status": "completed", "conclusion": "success",
        "repository": repository, "head_repository": repository]
      return row.merging(changes) { _, new in new }
    }
    func sources(_ rows: [Row]) throws -> [UpdateFeed.Run] {
      try UpdateFeed.sources(JSONSerialization.data(withJSONObject: ["workflow_runs": rows]))
    }
    precondition(UpdateFeed.feed.contains("event=workflow_dispatch") && UpdateFeed.feed.contains("branch=main"))
    reject { _ = try sources([]) }
    let fork: Row = ["id": 43, "full_name": "someone/tandem"]
    for change: Row in [["event": "push"], ["event": "pull_request"], ["status": "in_progress"],
      ["head_branch": "preview"], ["head_sha": "abc"], ["conclusion": "failure"],
      ["path": ".github/workflows/other.yml"], ["repository": fork], ["head_repository": fork],
      ["head_repository": NSNull()]]
    {
      reject { _ = try sources([run(123, change)]) }
    }
    // Same commit, two legitimate releases and a later successful Gate-only
    // dispatch. A push run must not win, even with a valid same-SHA artifact.
    let choices = try sources([run(122), run(124), run(123), run(125, ["event": "push"])])
    precondition(choices.map(\.id) == [124, 123, 122])
    let zip = root.appendingPathComponent("outer.zip")
    let size = try zip.resourceValues(forKeys: [.fileSizeKey]).fileSize!
    let digest = "sha256:" + (try UpdateFeed.hash(zip))
    func package(_ runID: Int, changes: Row = [:], origin: Row = [:]) -> Row {
      let source: Row = ["id": runID, "repository_id": 42, "head_repository_id": 42,
        "head_sha": sha, "head_branch": "main"]
      let row: Row = ["name": "Tandem-macOS", "id": runID + 333, "size_in_bytes": size,
        "expired": false, "digest": digest, "workflow_run": source.merging(origin) { _, new in new }]
      return row.merging(changes) { _, new in new }
    }
    func select(_ rows: [Row]) throws -> UpdateFeed.Artifact {
      try UpdateFeed.artifact(JSONSerialization.data(withJSONObject: ["artifacts": rows]), from: choices)
    }
    let info = try select([package(125), package(122), package(123)])
    precondition(info.id == 456)
    let fallback = try select([package(123, changes: ["expired": true]), package(122)])
    precondition(fallback.workflow_run?.id == 122)
    reject { _ = try select([]) }
    reject { _ = try select([package(125)]) }
    reject { _ = try select([package(123, changes: ["expired": true])]) }
    reject { _ = try select([package(123, changes: ["name": "Other"])]) }
    reject { _ = try select([package(123), package(123), package(122)]) }
    for origin: Row in [["head_branch": "preview"], ["head_sha": String(repeating: "b", count: 40)],
      ["repository_id": 43], ["head_repository_id": 43]]
    {
      reject { _ = try select([package(123, origin: origin), package(122)]) }
    }
    for change: Row in [["size_in_bytes": 0], ["size_in_bytes": 100_000_001], ["digest": NSNull()],
      ["digest": "sha256:invalid"], ["id": 0]]
    {
      reject { _ = try select([package(123, changes: change), package(122)]) }
    }
    // A newer release can be separated from its run by successful gate-only
    // dispatches and by other packages. Verify both lists before choosing.
    func paged(_ last: [Row], total: Int = 101) throws -> UpdateFeed.Artifact {
      let first = (301...400).map { package($0, origin: ["head_branch": "preview"]) }
      return try UpdateFeed.discover { route in
        let json: Row
        switch route {
        case UpdateFeed.feed:
          json = ["total_count": 101, "workflow_runs": (124...223).map { run($0) }]
        case UpdateFeed.feed + "&page=2":
          json = ["total_count": 101, "workflow_runs": [run(123)]]
        case UpdateFeed.packages:
          json = ["total_count": total, "artifacts": first]
        case UpdateFeed.packages + "&page=2":
          json = ["total_count": total, "artifacts": last]
        default: preconditionFailure("unexpected metadata route")
        }
        return try JSONSerialization.data(withJSONObject: json)
      }
    }
    let second = try paged([package(123)])
    precondition(second.id == info.id)
    reject { _ = try paged([]) }
    reject { _ = try paged([package(123, origin: ["head_repository_id": 43])]) }
    reject { _ = try paged([package(123), package(123, changes: ["id": 987])], total: 102) }
    print("PASS manual main macOS dispatch only, skip Gate-only run, reject conflicting provenance")
    let bad = try select([package(123, changes: ["digest": "sha256:" + String(repeating: "0", count: 64)])])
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
