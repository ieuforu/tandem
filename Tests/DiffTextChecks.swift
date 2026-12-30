import Foundation

enum DiffTextChecks {
  static func run() throws {
    for (input, expected) in [
      ("", [""]), ("\n\n", ["", "", ""]), ("a\r\nb\n\r\n", ["a", "b", "", ""]),
      ("+é\r\n-e\u{301}👩🏽‍💻\n@@ 项目\r", ["+é", "-e\u{301}👩🏽‍💻", "@@ 项目\r"]),
    ] {
      let lines = try DiffLines(input)
      precondition(lines.indices == expected.indices && lines.source.utf8.elementsEqual(input.utf8))
      for i in lines.indices { precondition(lines[i].utf8.elementsEqual(expected[i].utf8)) }
    }
    let first = String(repeating: "x", count: 16_383)
    let boundary = try DiffLines(first + "\r\n+新行")
    precondition(boundary.indices.count == 2 && boundary[0] == first && boundary[1] == "+新行")
    let dense = try DiffLines(String(repeating: "-a\n", count: 600_000))
    precondition(dense.source.utf8.count == 1_800_000 && dense.indices.count == 600_001)
    precondition(dense[0] == "-a" && dense[319_101] == "-a" && dense[599_999] == "-a" && dense[600_000].isEmpty)
    print("PASS lazy diff indexing, UTF-8, split CRLF, trailing lines and 1.8 MB patch")

    let changed = """
    diff --git a/a file.md b/a file.md
    --- a/a file.md
    +++ b/a file.md
    @@ -1 +1,2 @@
    --- a/this-is-content
    +++ b/this-is-content
    +\u{301}abc
    @@ -9 +10 @@
    -old
    +new

    """.replacingOccurrences(of: "\n", with: "\r\n")
    let deleted = "diff --git a/旧.md b/旧.md\n--- a/旧.md\n+++ /dev/null\n@@ -1 +0,0 @@\n-old\n"
    let renamed = "diff --git a/a b/b\nrename from a\nrename to b\n"
    let created = "diff --git a/c b/c\n--- /dev/null\n+++ b/c\n@@ -0,0 +1 @@\n+new"
    let chunks = [changed, deleted, renamed, created]
    let patch = try TurnPatch(chunks.joined())
    precondition(patch.files.map(\.path) == ["a file.md", "旧.md", "b", "c"])
    precondition(patch.files.map(\.added) == [3, 0, 0, 1] && patch.added == 4)
    precondition(patch.files.map(\.removed) == [2, 1, 0, 0] && patch.removed == 3)
    for i in chunks.indices { precondition(patch.text(for: i).utf8.elementsEqual(chunks[i].utf8)) }
    precondition(patch.text(for: -1).utf8.elementsEqual(chunks.joined().utf8))
    let quoted = try TurnPatch("diff --git a/x b/x\n+++ \"b/\\346\\226\\207.txt\"\n")
    precondition(quoted.files.first?.path == "文.txt")
    let unknown = try TurnPatch("legacy\n+content")
    precondition(unknown.files.isEmpty && unknown.text(for: -1) == "legacy\n+content")
    print("PASS turn patch file selection, exact copy, multiple hunks, move, add, delete and raw fallback")

    let anchors = patch.lines.indices.compactMap { patch.lines.reviewTarget(at: $0) }
    precondition(anchors.map(\.line) == [1, 1, 2, 9, 10, 1, 1])
    precondition(anchors.map(\.isDeletion) == [true, false, false, true, false, true, false])
    precondition(anchors.map(\.path) == Array(repeating: "a file.md", count: 5) + ["旧.md", "c"])
    precondition(anchors[2].excerpt.utf8.elementsEqual("+\u{301}abc".utf8))
    let rename = try TurnPatch("diff --git a/old b/new\n--- a/old\n+++ b/new\n@@ -9,2 +4,2 @@ context\n same\n-x\n\\ No newline at end of file\n+y")
    let relocated = rename.lines.indices.compactMap { rename.lines.reviewTarget(at: $0) }
    precondition(relocated.map(\.line) == [4, 10, 5] && relocated.map(\.path) == ["new", "old", "new"])
    let combined = """
    已暂存
    @@ -1 +1 @@
    -a
    +b

    未暂存
    @@ -1 +1 @@
    -b
    +c
    @@ -9223372036854775807,0 +99999999999 @@
    +bad
    """
    let git = try DiffLines(combined, review: .git(Change(path: "view.swift", status: "MM"), directory: "/other"))
    let staged = git.indices.compactMap { git.reviewTarget(at: $0) }
    precondition(staged.map(\.section) == ["已暂存", "已暂存", "未暂存", "未暂存"])
    precondition(staged.allSatisfy { $0.path == "/other/view.swift" && $0.line == 1 })
    let file = try DiffLines("+@@ -1 +1 @@\n++new\n+\n… 已截取前 256 KB", review: .git(Change(path: "new", status: "??")))
    precondition(file.indices.compactMap { file.reviewTarget(at: $0)?.line } == [1, 2, 3])
    precondition(file.reviewTarget(at: 1)?.excerpt == "++new")
    precondition(dense.reviewTarget(at: 0) == nil && git.reviewTarget(at: -1) == nil)
    print("PASS review anchors for original and new lines, renames, Git stages, literal additions and invalid headers")

    let root = URL(fileURLWithPath: "/fixture", isDirectory: true)
    // Darwin normalizes both spellings when appending file path components.
    let firstFile = URL(string: "file:///fixture/%C3%A9.txt")!
    let otherFile = URL(string: "file:///fixture/e%CC%81.txt")!
    precondition(!firstFile.path.utf8.elementsEqual(otherFile.path.utf8))
    func key(_ file: URL?, revision: Int = 0) -> BrowserRequest {
      BrowserRequest(root: root, directory: root, file: file, revision: revision)
    }
    let preview = BrowserPreview(request: key(firstFile), content: "first")
    precondition(preview.matching(key(firstFile))?.content == "first")
    precondition(preview.matching(key(otherFile)) == nil && preview.matching(key(firstFile, revision: 1)) == nil)
    let listing = BrowserPreview(request: key(nil), entries: [ProjectEntry(url: firstFile, directory: false)])
    precondition(listing.matching(key(firstFile)) == nil && preview.matching(key(nil)) == nil)
    print("PASS file previews and directory rows track exact selection and refresh")
  }
}
