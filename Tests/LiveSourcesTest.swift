import Foundation

@main struct LiveSourcesTest {
  actor Counts {
    var events = 0, builds = 0
    func record(_ change: Bool) {
      events += 1
      if change { builds += 1 }
    }
  }

  static func main() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let first = root.appendingPathComponent("one.swift")
    let second = root.appendingPathComponent("two.swift")
    try Data("a".utf8).write(to: first)
    try Data("b".utf8).write(to: second)

    let inputs = LiveSources([first, second])
    let counts = Counts()
    let reader = Task {
      for await _ in inputs.events {
        await counts.record(inputs.changed())
      }
    }
    defer { reader.cancel() }
    func expect(_ builds: Int) async throws {
      let limit = ContinuousClock.now + .seconds(4)
      while await counts.builds < builds, ContinuousClock.now < limit {
        try await Task.sleep(for: .milliseconds(20))
      }
      let actual = await counts.builds
      precondition(actual == builds, "expected \(builds) changes, got \(actual)")
    }

    try await expect(1)
    try await Task.sleep(for: .seconds(1))
    let idleEvents = await counts.events
    precondition(idleEvents == 1)
    print("PASS initial snapshot, no idle scans")

    try Data("ignored".utf8).write(to: root.appendingPathComponent("other"))
    try Data("a".utf8).write(to: first, options: .atomic)
    try await Task.sleep(for: .milliseconds(450))
    let unchanged = await counts.builds
    precondition(unchanged == 1)
    try Data("c".utf8).write(to: first)
    try await expect(2)
    print("PASS unrelated writes, identical replacement and subsequent in-place edit")

    for i in 1...8 { try Data("\(i)".utf8).write(to: first, options: .atomic) }
    try Data("last".utf8).write(to: second, options: .atomic)
    try await expect(3)
    try await Task.sleep(for: .milliseconds(350))
    try await expect(3)
    let current = await inputs.stillCurrent()
    precondition(current)
    print("PASS multi-file saves trigger one build")

    try Data("newer".utf8).write(to: first)
    let stale = await inputs.stillCurrent()
    precondition(!stale)
    try await expect(4)
    try fm.removeItem(at: second)
    try await expect(5)
    try Data("back".utf8).write(to: second)
    try await expect(6)
    try Data("ready".utf8).write(to: second)
    try await expect(7)
    print("PASS stale build rejected, deletion, source recreation and in-place edit")
  }
}
