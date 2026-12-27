import Foundation

enum ActivityFilterChecks {
  @MainActor static func run() async throws {
    typealias Request = ActivityFilter.Request
    let text = String(repeating: "compile\n", count: 225_000) + "café 🧪\r\n"
    let run = ToolActivity(kind: .shell, state: .active, actions: [.command])
    let first = Line(id: "a", kind: .tool, text: "git status\n" + text, label: "终端 · running", activity: run)
    let other = Line(id: "b", kind: .tool, text: "swift test\n", label: "终端 · running", activity: run)
    var rows = [first, other]
    func request(_ query: String) -> Request { Request(query: query, records: rows) }
    var search = ActivityFilter()
    let initial = request("Cafe\u{301}")
    search.submit(initial)
    let generation = search.generation
    let found = try await readProject { try initial.scan(after: nil) }
    for _ in 0..<40 {
      rows[0].text += "more\n"
      search.submit(request(initial.query))
      precondition(search.generation == generation)
    }
    search.receive(found, generation: generation)
    let current = request(initial.query)
    let visible = current.visible(search.matches)
    precondition(search.pending == current && visible.count == 1 && visible[0].id == "a")
    precondition(SourceText.identical(visible[0].text, rows[0].text))
    rows[1].text += "CAFÉ"
    let next = request(initial.query)
    search.submit(next)
    let both = try await readProject { try next.scan(after: found) }
    search.receive(both, generation: generation)
    precondition(search.pending == nil && next.visible(search.matches).map(\.id) == ["b", "a"])
    rows.swapAt(0, 1)
    let reordered = request(initial.query)
    precondition(reordered != next && reordered.visible(search.matches).map(\.id) == ["a", "b"])
    rows[0].text = "replaced"
    let corrected = request(initial.query)
    precondition(corrected.visible(search.matches).map(\.id) == ["a"])
    let checked = try await readProject { try corrected.scan(after: both) }
    precondition(corrected.visible(checked).map(\.id) == ["a"])
    print("PASS Activity search during continuous output, exact copy source, reordering and replacement")

    let title = request("运行 gIt")
    search.submit(title)
    let pending = search.generation
    let git = try await readProject { try title.scan(after: checked) }
    precondition(title.visible(git).map(\.id) == ["a"])
    let label = request("终端")
    search.submit(label)
    precondition(search.matches == nil && search.generation != pending)
    search.receive(git, generation: pending)
    precondition(search.matches == nil && search.pending == label && label.visible(git).isEmpty)
    let all = try await readProject { try label.scan(after: git) }
    precondition(label.visible(all).count == 2)
    let active = search.generation
    let blank = request("")
    search.submit(blank)
    search.receive(all, generation: active)
    precondition(search.matches == nil && search.pending == nil && blank.visible(nil).count == 2)
    print("PASS Activity title and label matching, clearing search and rejecting stale results")
  }
}
