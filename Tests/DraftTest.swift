import Foundation
#if canImport(AppKit)
import AppKit
import ImageIO
import UniformTypeIdentifiers
#endif

@main struct DraftTest {
  #if canImport(AppKit)
  static func checkPhotos() throws {
    precondition(!Thread.isMainThread)
    let space = CGColorSpace(name: CGColorSpace.displayP3)!
    let format = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    let canvas = CGContext(data: nil, width: 128, height: 80, bitsPerComponent: 8,
      bytesPerRow: 0, space: space, bitmapInfo: format)!
    // Each corner has a distinct color. Both mirroring and a rotation
    // in the wrong direction would move the wrong one to the top left.
    for y in 0...1 {
      for x in 0...1 {
        canvas.setFillColor(red: CGFloat(x), green: CGFloat(y), blue: 0, alpha: 1)
        canvas.fill(CGRect(x: x * 64, y: y * 40, width: 64, height: 40))
      }
    }
    let image = canvas.makeImage()!
    let marker = "PRIVATE.tandem.test"
    func fixture(_ type: UTType, _ orientation: Int, count: Int = 1) -> Data {
      let bytes = CFDataCreateMutable(nil, 0)!
      let dest = CGImageDestinationCreateWithData(bytes, type.identifier as CFString, count, nil)!
      let properties: [CFString: Any] = [
        kCGImagePropertyOrientation: orientation, kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 72,
        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: marker],
      ]
      for _ in 0..<count { CGImageDestinationAddImage(dest, image, properties as CFDictionary) }
      precondition(CGImageDestinationFinalize(dest))
      return bytes as Data
    }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
    defer { try? FileManager.default.removeItem(at: url) }
    for type in [UTType.jpeg, .tiff, .heic, .png] {
      for orientation in type == .jpeg ? Array(1...8) : [1, 6] {
        let data = fixture(type, orientation)
        try data.write(to: url, options: .atomic)
        let selected = DraftPNG.Version(url)
        guard case .png(let png) = DraftPNG.prepare(.clipboard(data, png: type == .png)),
          case .png(let fromFile) = DraftPNG.prepare(.file(url), matching: selected),
          let source = CGImageSourceCreateWithData(png as CFData, nil),
          let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let result = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { preconditionFailure("Failed to convert \(type) orientation \(orientation)") }
        precondition(png == fromFile && png.starts(with: DraftPNG.signature))
        precondition(png.range(of: Data(marker.utf8)) == nil && (info[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
        precondition(result.colorSpace?.name == CGColorSpace.displayP3)
        let swap = orientation >= 5
        precondition(result.width == (swap ? 80 : 128) && result.height == (swap ? 128 : 80))
        precondition(abs((info[kCGImagePropertyDPIWidth] as? Double ?? 0) - (swap ? 72 : 144)) < 0.1)
        precondition(abs((info[kCGImagePropertyDPIHeight] as? Double ?? 0) - (swap ? 144 : 72)) < 0.1)
        let pixel = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
          bytesPerRow: 4, space: space, bitmapInfo: format)!
        pixel.draw(result.cropping(to: CGRect(x: 8, y: 8, width: 1, height: 1))!,
          in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let rgb = pixel.data!.assumingMemoryBound(to: UInt8.self)
        precondition((rgb[0] > 128) == [2, 3, 7, 8].contains(orientation))
        precondition((rgb[1] > 128) == [1, 2, 5, 8].contains(orientation))
        if type == .jpeg || type == .png {
          precondition(DraftPNG.prepare(.clipboard(data.dropLast(), png: false)) == nil)
        }
        try png.write(to: url, options: .atomic)
        precondition(DraftPNG.prepare(.file(url), matching: selected) == nil)
      }
    }
    let padded = fixture(.jpeg, 1) + Data([0, 0])
    guard case .png = DraftPNG.prepare(.clipboard(padded, png: false)) else { preconditionFailure("JPEG padding") }
    precondition(DraftPNG.prepare(.clipboard(padded, png: true)) == nil)
    let pages = fixture(.tiff, 1, count: 2)
    guard case .other(let original) = DraftPNG.prepare(.clipboard(pages, png: false)), original == pages
    else { preconditionFailure("Flattened a multi-page TIFF") }
    print("PASS background JPEG/HEIC/TIFF/PNG, EXIF transforms, P3, DPI, metadata, versions and multi-page fallback")
  }

  @MainActor static func checkEditorSnapshots() {
    let text = String(repeating: "中文输入 👩🏾‍💻 e\u{301}\n", count: 400)
    let storage = NSTextStorage(string: text)
    let font = NSFont.systemFont(ofSize: 15)
    let maximum = 6 * NSLayoutManager().defaultLineHeight(for: font)
    var height = DraftHeight()
    var typed = text
    for suffix in ["z", "h", "中", "👩🏾‍💻", "\r\n", "e\u{301}", "\0", "\u{FEFF}"] {
      storage.append(NSAttributedString(string: suffix))
      typed += suffix
      let draft = storage.string
      precondition(DraftRecovery.identical(draft, typed))
      precondition(DraftRecovery.identical(draft, storage.string))
      precondition(height.measure(draft, width: 612, font: font) == maximum)
    }
    for (a, b) in [("a\u{340}", "a\u{300}"), ("é", "e\u{301}"), ("\0x", "\0y"), ("👩🏾‍💻", "👩🏼‍💻")] {
      let first = NSTextStorage(string: typed + a).string
      let next = NSTextStorage(string: typed + b).string
      precondition(!DraftRecovery.identical(first, next) && !DraftRecovery.identical(first, typed + b))
    }

    // A previously overflowing prefix must not keep a resized, replaced
    // or shortened draft at six rows.
    let narrow = String(repeating: "i", count: 1_040)
    precondition(height.measure(narrow, width: 282, font: font) == maximum)
    precondition(height.measure(narrow, width: 1_120, font: font) < maximum)
    precondition(height.measure(typed, width: 612, font: font) == maximum)
    let large = NSFont.systemFont(ofSize: 22)
    let raised = 6 * NSLayoutManager().defaultLineHeight(for: large)
    precondition(height.measure(typed, width: 612, font: large) == raised)
    precondition(height.measure(String(repeating: "\u{200B}", count: typed.utf16.count),
      width: 612, font: large) < raised)
    precondition(height.measure(typed, width: 612, font: font) == maximum)
    precondition(height.measure("短稿", width: 612, font: font) < maximum)
    print("PASS native draft snapshots, literal edits and height after typing, resizing, font changes and deletion")
  }

  @MainActor static func checkLayoutReuse() {
    let font = NSFont.systemFont(ofSize: 15)
    let maximum = 6 * NSLayoutManager().defaultLineHeight(for: font)
    let paragraph = String(repeating: "输入 abc 👩🏾‍💻 e\u{301} ", count: 260)
    let storage = NSTextStorage(string: paragraph)
    var height = DraftHeight()
    // Inline and full-row proposals recur during placement and on content
    // updates. Replacing an IME candidate after the prefix needs no layout.
    for suffix in ["z", "zh", "zhong", "中", "钟", "种", "", "🙂"] {
      storage.replaceCharacters(in: NSRange(location: paragraph.utf16.count,
        length: storage.length - paragraph.utf16.count), with: suffix)
      let draft = storage.string
      precondition(!DraftHeight.hasLineBreak(draft))
      for width: CGFloat in [320, 750, 320, 750] {
        precondition(height.measure(draft, width: width, font: font) == maximum)
      }
    }
    precondition(height.layouts == 2)
    for short in ["a\u{340}", "a\u{300}", "换行\n", ""] {
      let before = height.layouts
      for width: CGFloat in [320, 750, 320, 750] {
        precondition(height.measure(short, width: width, font: font) < maximum)
      }
      precondition(height.layouts == before + 2)
    }
    // A literal change must survive even in the middle of an otherwise
    // identical snapshot, including a surrogate pair across a block edge.
    let pad = String(repeating: "字", count: 1023) + "🙂" + String(repeating: "a", count: 3072)
    for index in [0, 1023, 1025, 2048, pad.utf16.count] {
      func snapshot(_ insert: String) -> String {
        let text = NSTextStorage(string: pad)
        text.replaceCharacters(in: NSRange(location: index, length: 0), with: insert)
        return text.string
      }
      let a = snapshot("a\u{340}"), b = snapshot("a\u{300}")
      precondition(DraftRecovery.identical(a, snapshot("a\u{340}")))
      precondition(!DraftRecovery.identical(a, b))
      for insert in ["\n", "\r\n", "\r", "\u{2028}", "\u{FEFF}", "\0"] {
        let text = snapshot(insert)
        precondition(DraftHeight.hasLineBreak(text) == insert.utf8.contains(10))
      }
    }
    print("PASS two layouts across 32 long draft proposals, exact short drafts and UTF-16 block boundaries")
  }

  @MainActor static func checkHeight() {
    var height = DraftHeight()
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
          precondition(height.measure(draft, width: width, font: font) == expected)
        }
      }
    }
    print("PASS composer height matches full layout across fonts, widths, trailing newlines and long pastes")
  }
  #endif
  static func main() async throws {
    #if canImport(AppKit)
    try await Task.detached { try checkPhotos() }.value
    checkHeight()
    checkEditorSnapshots()
    checkLayoutReuse()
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
    precondition(DraftPNG.read(file) == data)
    let handle = try FileHandle(forWritingTo: file)
    try handle.truncate(atOffset: UInt64(DraftPNG.byteLimit + 1))
    precondition(DraftPNG.read(file) == nil)
    try handle.seek(toOffset: 0)
    try handle.write(contentsOf: Data([0xff, 0xd8, 0xff, 0xe0]))
    precondition(DraftPNG.read(file) == nil)
    try handle.truncate(atOffset: 0)
    try handle.close()
    precondition(DraftPNG.read(file) == nil && DraftPNG.read(file.deletingLastPathComponent()) == nil)
    print("PASS image byte and pixel limits, empty files and folders")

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
      precondition(DraftPNG.read(link, matching: versions[1]) == data)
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
      precondition(DraftPNG.read(file, matching: DraftPNG.Version(file)) == data)
      print("PASS queued selection, missing file, renamed export, retargeted link and same-size overwrite")
    #endif
  }
}
