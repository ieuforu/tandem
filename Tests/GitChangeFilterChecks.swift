import Foundation

enum GitChangeFilterChecks {
  static func run() async throws {
    try DiffTextChecks.run()
    let codes = [" M", "M ", "MM", "A ", " D", "AM", "R ", "RM", "??", "DD", "AU", "UD", "UA", "DU", "AA", "UU"]
    let rows = codes.enumerated().map {
      Change(path: "项目/Code #\($0.offset).swift", status: $0.element)
    }
    for (scope, expected) in [(GitChangeFilter.Scope.all, codes),
      (.staged, ["M ", "MM", "A ", "AM", "R ", "RM"]),
      (.unstaged, [" M", "MM", " D", "AM", "RM"]), (.untracked, ["??"]),
      (.conflicts, Array(codes.suffix(7)))] {
      let matches = try GitChangeFilter(scope: scope).matches(rows)
      precondition(matches.map(\.status) == expected)
    }
    let staged = GitChangeFilter(scope: .staged, query: "目/cODE #2")
    let exact = try staged.matches(rows)
    precondition(exact.map(\.status) == ["MM"])
    let empty = try GitChangeFilter(scope: .untracked, query: "#2").matches(rows)
    precondition(empty.isEmpty && !GitChangeFilter().active)
    print("PASS path filtering, staged and unstaged changes, untracked files and all merge conflicts")

    let added = Change(path: "é", status: "A ")
    let before = Change(path: "é", status: "??")
    let removed = Change(path: "é", status: "D ")
    let other = Change(path: "e\u{301}", status: "??")
    let all = GitChangeFilter()
    precondition(all.refresh(before, in: [other, added])?.id == added.id)
    precondition(all.refresh(before, in: [other]) == nil)
    precondition(all.refresh(before, in: [added, removed]) == nil)
    precondition(all.refresh(removed, in: [before, removed])?.id == removed.id)
    precondition(GitChangeFilter(scope: .untracked).refresh(before, in: [added]) == nil)
    print("PASS refresh follows a status change without crossing paths or filter scopes")

    let renamed = Change(path: "Sources/new.swift", status: "R ", originalPath: "原来/Old.swift")
    let edited = Change(path: renamed.path, status: "RM", originalPath: renamed.originalPath)
    let different = Change(path: renamed.path, status: "RM", originalPath: "Other.swift")
    precondition(renamed.displayPath == "原来/Old.swift → Sources/new.swift")
    precondition(all.refresh(renamed, in: [different]) == nil)
    precondition(all.refresh(renamed, in: [edited])?.id == edited.id)
    for key in ["原来/oLD", "sources/new"] {
      let result = try GitChangeFilter(scope: .unstaged, query: key).matches([renamed, edited])
      precondition(result.map(\.id) == [edited.id])
    }
    let newline = Change(path: "old\nfile", status: "??")
    precondition(!newline.displayPath.contains("\n") && newline.path.contains("\n"))
    let ordinary = "中文/עברית/ملف-👨‍👩‍👧.txt"
    precondition(Change(path: ordinary, status: "??").displayPath.utf8.elementsEqual(ordinary.utf8))
    let disguised = "中文\u{202e}txt\u{2028}line\u{2029}👨‍👩‍👧"
    let entry = Change(path: disguised, status: "R ", originalPath: "a\u{2066}b")
    precondition(entry.path.utf8.elementsEqual(disguised.utf8) && entry.originalPath == "a\u{2066}b")
    precondition(!entry.displayPath.unicodeScalars.contains {
      $0.properties.isBidiControl || CharacterSet.newlines.contains($0)
    })
    precondition(entry.displayPath.contains("\\u{") && entry.displayPath.contains("中文")
      && entry.displayPath.contains("👨‍👩‍👧"))
    print("PASS rename filtering, old paths, source changes and visible line breaks")

    let start = AsyncStream.makeStream(of: Void.self)
    let gate = DispatchSemaphore(value: 0)
    let work = Task {
      try await readProject {
        start.continuation.yield()
        precondition(gate.wait(timeout: .now() + 5) == .success)
        precondition(Task.isCancelled)
        return "stale"
      }
    }
    for await _ in start.stream { break }
    work.cancel()
    gate.signal()
    do {
      _ = try await work.value
      preconditionFailure("cancelled preview published a stale result")
    } catch is CancellationError {}
    let alreadyCancelled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await readProject { () -> String in preconditionFailure("cancelled before read") }
    }
    do {
      _ = try await alreadyCancelled.value
      preconditionFailure("cancelled preview started")
    } catch is CancellationError {}
    print("PASS pending and in-flight preview cancellation")
  }
}
