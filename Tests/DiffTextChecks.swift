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
