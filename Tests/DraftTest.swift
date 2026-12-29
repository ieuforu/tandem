import Foundation
#if canImport(AppKit)
import AppKit
#endif

@main struct DraftTest {
  #if canImport(AppKit)
  @MainActor static func checkHeight() {
    let samples = ["", "单行", "行尾\n", "行尾\r\n", "第一行\u{2028}", "a\nb\nc\nd\ne\nf",
      String(repeating: "中文输入👩🏾‍💻 e\u{301}\t第二段 \n", count: 200),
      String(repeating: "a", count: 12_000),
      String(repeating: " ", count: 1_100) + "短",
      String(repeating: "\u{200B}", count: 1_500) + "正文\n",
      String(repeating: "i", count: 1_040), String(repeating: "字", count: 1_025)]
    for size: CGFloat in [12, 15, 22] {
      let font = NSFont.systemFont(ofSize: size)
      let maximum = 6 * NSLayoutManager().defaultLineHeight(for: font)
      for width: CGFloat in [80, 282, 612, 1120] {
        for draft in samples {
          let body = draft.last?.isNewline == true ? draft + " " : draft
          let full = (body as NSString).boundingRect(
            with: NSSize(width: width - 10, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
          let expected = min(maximum, max(22, ceil(full.height) + 3))
          precondition(DraftHeight.measure(draft, width: width, font: font) == expected)
        }
      }
    }
    print("PASS composer height matches full layout across fonts, widths, trailing newlines and long pastes")
  }
  #endif
  static func main() async throws {
    #if canImport(AppKit)
    checkHeight()
    #endif
    // Some input methods publish intermediate candidates before the
    // rejection arrives. Others publish only after the user confirms.
    for eager in [true, false] {
      for base in ["", "abc", "🙂e\u{301}", "a\n"] {
        for prompt in ["failed", "中\r", "a\nb", "🙂e\u{301}"] {
          let previous = eager ? base + "zh" : base
          let restored = previous.isEmpty ? prompt : prompt + "\n" + previous
          let marked = base + "zhong"
          let draft = DraftRecovery.merge(marked, replacing: previous, in: restored)!
          precondition(draft.utf8.elementsEqual((prompt + "\n" + marked).utf8))
          let confirmed = DraftRecovery.merge(base + "中", replacing: marked, in: draft)!
          precondition(confirmed.utf8.elementsEqual((prompt + "\n" + base + "中").utf8))
          let direct = DraftRecovery.merge(base + "中", replacing: previous, in: restored)!
          precondition(direct.utf8.elementsEqual(confirmed.utf8))
          let cancelled = DraftRecovery.merge("", replacing: marked, in: draft)!
          precondition(cancelled.utf8.elementsEqual(prompt.utf8))
        }
      }
    }
    // A matching substring without the separator, an empty prefix, and
    // canonically equivalent spellings are not a restoration.
    for (model, previous) in [("old", "old"), ("prefixold", "old"), ("\nold", "old"),
      ("first\nother", "old"), ("first\né", "e\u{301}"), ("first\na\u{340}", "a\u{300}")] {
      precondition(DraftRecovery.merge("new", replacing: previous, in: model) == nil)
    }
    // The send cleared the model. A keystroke before or after the editor
    // resets its snapshot must never restore the sent prompt.
    for previous in ["sent", ""] {
      precondition(DraftRecovery.merge("next", replacing: previous, in: "") == nil)
    }
    print("PASS 32 draft recovery paths, exact suffix matching and edits after send")

    let recovered = [UUID(), UUID()]
    for count in 0...12 {
      let ids = (0..<count).map { _ in UUID() }
      for start in 0...count {
        for end in start...count {
          let range = start..<end
          let batch = [UUID(), UUID()]
          let direct = DraftRecovery.photoRange(range, expected: ids, current: ids, inserting: batch)
          precondition(direct == range)
          let moved = DraftRecovery.photoRange(range, expected: ids, current: recovered + ids, inserting: batch)
          precondition(moved == (count == 0 ? nil : (start + 2)..<(end + 2)))
          let stale = ids + [UUID()]
          precondition(DraftRecovery.photoRange(range, expected: ids, current: stale, inserting: []) == nil)
          precondition(DraftRecovery.photoRange(range, expected: ids, current: recovered + ids,
            inserting: recovered) == nil)
        }
      }
    }
    precondition(DraftRecovery.photoRange(0..<3, expected: recovered, current: recovered, inserting: []) == nil)
    precondition(DraftRecovery.photoRange(0..<1, expected: recovered, current: recovered.reversed(),
      inserting: []) == nil)
    let next = [UUID(), UUID()]
    for current in [[], recovered, [recovered[0]], Array(recovered.reversed()), recovered + [UUID()], [UUID(), UUID()]] {
      let redo = DraftRecovery.photoRange(0..<0, expected: [], current: current, inserting: next, pending: recovered)
      precondition(redo == (current.isEmpty || current == recovered ? current.count..<current.count : nil))
    }
    precondition(DraftRecovery.photoRange(0..<0, expected: [], current: recovered,
      inserting: [recovered[0]], pending: recovered) == nil)
    print("PASS attachment undo ranges, recovered prefixes, stale replacements and duplicate prevention")

    precondition(DraftPNG.fits(width: 8192, height: 8192))
    for (width, height) in [(8193, 8192), (Int.max, Int.max), (0, 1), (1, 0), (-1, 1)] {
      precondition(!DraftPNG.fits(width: width, height: height))
    }
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
    defer { try? FileManager.default.removeItem(at: file) }
    let data = Data([137, 80, 78, 71, 13, 10, 26, 10]) + Data(repeating: 7, count: 1_048_577)
    try data.write(to: file)
    precondition(DraftPNG.read(file) == .png(data))
    let handle = try FileHandle(forWritingTo: file)
    try handle.truncate(atOffset: UInt64(DraftPNG.byteLimit + 1))
    precondition(DraftPNG.read(file) == nil)
    try handle.seek(toOffset: 0)
    try handle.write(contentsOf: Data([0xff, 0xd8, 0xff, 0xe0]))
    precondition(DraftPNG.read(file) == .other)
    try handle.truncate(atOffset: 0)
    try handle.close()
    precondition(DraftPNG.read(file) == nil && DraftPNG.read(file.deletingLastPathComponent()) == nil)
    print("PASS screenshot byte and pixel limits, empty files and folders")

    #if !LEGACY_IMAGE_IMPORT_QUEUE
      let fs = FileManager.default
      let link = file.appendingPathExtension("link"), moved = file.appendingPathExtension("moved")
      let other = file.appendingPathExtension("other")
      defer { for url in [link, moved, other] { try? fs.removeItem(at: url) } }
      try data.write(to: file)
      try fs.createSymbolicLink(at: link, withDestinationURL: file)
      let selected = DraftPNG.Selection([file, link, other])
      let versions = await selected.versions()
      precondition(versions.count == 3 && versions[0] == versions[1] && versions[2] == .unavailable)
      precondition(DraftPNG.read(link, matching: versions[1]) == .png(data))
      var changed = data
      changed[changed.count - 1] = 0
      try changed.write(to: other)
      precondition(DraftPNG.read(other, matching: versions[2]) == nil)
      try fs.removeItem(at: link)
      try fs.createSymbolicLink(at: link, withDestinationURL: other)
      precondition(DraftPNG.read(link, matching: versions[1]) == nil)
      try fs.moveItem(at: file, to: moved)
      precondition(DraftPNG.read(file, matching: versions[0]) == nil)
      try changed.write(to: file)
      precondition(DraftPNG.read(file, matching: versions[0]) == nil)
      let date = Date(timeIntervalSince1970: 1_700_000_000)
      try fs.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
      let before = DraftPNG.Version(file)
      try await Task.sleep(for: .milliseconds(30))
      let writer = try FileHandle(forWritingTo: file)
      try writer.write(contentsOf: data)
      try writer.close()
      try fs.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
      precondition(DraftPNG.read(file, matching: before) == nil)
      precondition(DraftPNG.read(file, matching: DraftPNG.Version(file)) == .png(data))
      print("PASS queued selection, missing file, renamed export, retargeted link and same-size overwrite")
    #endif
  }
}
