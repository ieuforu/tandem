import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// Keep the UTF-8 storage and one offset per row. LazyVStack requests
// text only for visible lines, even for a multi-megabyte patch.
struct DiffLines: Sendable {
  let source: String
  fileprivate let starts: [Int]
  var indices: Range<Int> { starts.indices }

  private(set) var review: DiffReviewInput?
  private var locations = DiffLocations()

  func reviewTarget(at row: Int, source: String? = nil) -> DiffReviewTarget? {
    locations.target(self, row: row, source: source)
  }

  fileprivate mutating func setReview(_ input: DiffReviewInput) throws {
    review = input
    locations = try DiffLocations(self, input)
  }

  init(_ value: String, review: DiffReviewInput? = nil) throws {
    var text = value
    starts = try text.withUTF8 { bytes in
      var offsets = [0]
      for chunk in stride(from: 0, to: bytes.count, by: 16_384) {
        try Task.checkCancellation()
        for i in chunk..<min(chunk + 16_384, bytes.count) where bytes[i] == 10 {
          offsets.append(i + 1)
        }
      }
      return offsets
    }
    source = text
    if let review { try setReview(review) }
  }

  subscript(_ row: Int) -> String {
    var text = source
    return text.withUTF8 { bytes in
      let start = starts[row]
      var end = bytes.count
      if row + 1 < starts.count {
        end = starts[row + 1] - 1
        if end > start && bytes[end - 1] == 13 { end -= 1 } // CRLF
      }
      return String(decoding: bytes[start..<end], as: UTF8.self)
    }
  }
}

private func displayDiffPath(_ name: String) -> String {
  func hidden(_ scalar: Unicode.Scalar) -> Bool {
    scalar.properties.isBidiControl || scalar.properties.generalCategory == .control
      || scalar == "\u{2028}" || scalar == "\u{2029}"
  }
  guard name.unicodeScalars.contains(where: hidden) else { return name }
  let escaped = name.unicodeScalars.map { $0.escaped(asASCII: hidden($0)) }.joined()
  return "\"" + escaped + "\""
}

// The line number is in the *source* for removals and the destination for
// additions/context. Never infer a file or a line number from a displayed row.
struct DiffReviewTarget: Hashable, Sendable {
  // Short labels are for display. Two turns can repeat the same edit ID,
  // file, line and text. Preserve the history's disambiguation of duplicates.
  struct Event: Hashable, Sendable {
    let item: Data
    let snapshot: UUID?
    let index: Int
  }
  let path: String
  let line: Int
  let isDeletion: Bool
  let excerpt: String
  let section: String
  var event: Event?

  static func == (a: Self, b: Self) -> Bool {
    a.line == b.line && a.isDeletion == b.isDeletion && a.section == b.section && a.event == b.event
      && SourceText.identical(a.path, b.path) && SourceText.identical(a.excerpt, b.excerpt)
  }
}

// A single visible diff may contain multiple files, two Git stages, or
// literal file bodies. Keep their byte boundaries separate from the text.
struct DiffReviewInput: Equatable, Sendable {
  fileprivate struct Part: Equatable, Sendable {
    enum Format { case git, untracked, unified, added, deleted }
    let path: String
    var oldPath: String? = nil
    var bytes: Range<Int> = 0..<Int.max
    let format: Format
    let section: String
    var event: DiffReviewTarget.Event?

    static func == (a: Self, b: Self) -> Bool {
      a.format == b.format && a.bytes == b.bytes && a.section == b.section && a.event == b.event
        && SourceText.identical(a.path, b.path)
        && SourceText.identical(a.oldPath ?? "", b.oldPath ?? "")
    }
  }
  fileprivate let parts: [Part]

  static func git(_ change: Change, directory: String? = nil) -> Self {
    guard change.readable, Change.conflict(change.status) == nil else { return Self(parts: []) }
    func qualified(_ path: String) -> String {
      guard let directory else { return displayDiffPath(path) }
      return displayDiffPath(directory + (directory.hasSuffix("/") ? "" : "/") + path)
    }
    let untracked = change.status == "??"
    return Self(parts: [Part(path: qualified(change.path), oldPath: change.originalPath.map(qualified),
      format: untracked ? .untracked : .git, section: untracked ? "未跟踪" : "Git 工作区")])
  }

  fileprivate static func edit(_ path: String, _ kind: String, section: String,
    bytes: Range<Int> = 0..<Int.max, destination: String? = nil) -> Part {
    Part(path: displayDiffPath(destination ?? path), oldPath: destination.map { _ in displayDiffPath(path) },
      bytes: bytes,
      format: kind == "add" ? .added : kind == "delete" ? .deleted : .unified, section: section)
  }

  #if !PROJECT_READER_TEST || HISTORY_OFFLINE
  static func history(_ row: Line, id: FileChangeHistory.Event.ID? = nil) -> Self {
    #if LEGACY_FILE_EDITS || LEGACY_ACTIVITY
      return Self(parts: [])
    #else
      guard let activity = row.activity, activity.kind == .edit, activity.state == .done else {
        return Self(parts: [])
      }
      let source = "历史编辑 " + String(row.id.suffix(8))
      let event = DiffReviewTarget.Event(item: Data(row.id.utf8), snapshot: id?.snapshot, index: id?.index ?? 0)
      return Self(parts: activity.fileEdits.enumerated().compactMap { i, edit in
        guard edit.body.lowerBound >= 0, edit.body.upperBound <= row.text.utf8.count else { return nil }
        var part = Self.edit(edit.path, edit.kind, section: source + " · \(i + 1)", bytes: edit.body,
          destination: edit.reviewDestination)
        part.event = event
        return part
      })
    #endif
  }
  #endif
}

#if (!PROJECT_READER_TEST || HISTORY_OFFLINE) && !LEGACY_FILE_EDITS && !LEGACY_ACTIVITY
private extension ToolActivity.FileEdit {
  var reviewDestination: String? {
    #if LEGACY_ACTIVITY_METADATA
      return nil
    #else
      return destination
    #endif
  }
}
#endif

// A signed 32-bit number per row in reviewable diffs only. Zero denotes
// metadata. Store file/stage labels once per section, never per line.
private struct DiffLocations: Sendable {
  struct Section: Sendable {
    let start: Int
    let part: DiffReviewInput.Part
    let name: String
  }
  var numbers: [Int32] = []
  var sections: [Section] = []

  private struct Hunk {
    var old, new: Range<Int>
    init?(_ header: String) {
      func span(_ token: Substring, _ sign: Character) -> Range<Int>? {
        guard token.first == sign else { return nil }
        let parts = token.dropFirst().split(separator: ",", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count),
          parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }), let start = Int(parts[0]),
          let count = parts.count == 2 ? Int(parts[1]) : 1,
          count >= 0, count <= Int32.max, start >= (count == 0 ? 0 : 1),
          start <= Int(Int32.max) - count + 1 else { return nil }
        return start..<(start + count)
      }
      let fields = header.split(separator: " ", maxSplits: 4)
      guard fields.count >= 4, fields[0] == "@@", fields[3] == "@@",
        let left = span(fields[1], "-"), let right = span(fields[2], "+") else { return nil }
      old = left
      new = right
    }

    mutating func number(_ marker: UInt8) -> Int32? {
      switch marker {
      case 45 where !old.isEmpty: return -Int32(old.removeFirst())
      case 43 where !new.isEmpty: return Int32(new.removeFirst())
      case 32 where !new.isEmpty && !old.isEmpty:
        old.removeFirst()
        return Int32(new.removeFirst())
      case 92: return 0 // \ No newline at end of file
      default: return nil
      }
    }
  }

  init() {}

  init(_ lines: DiffLines, _ input: DiffReviewInput) throws {
    guard !input.parts.isEmpty else { return }
    numbers = .init(repeating: 0, count: lines.starts.count)
    var row = 0
    var text = lines.source
    try text.withUTF8 { bytes in
      for part in input.parts where !part.path.isEmpty && !part.bytes.isEmpty {
        while row < lines.starts.count && lines.starts[row] < part.bytes.lowerBound { row += 1 }
        let first = row
        var name = part.section
        var hunk: Hunk?
        while row < lines.starts.count && lines.starts[row] < min(part.bytes.upperBound, bytes.count) {
          defer { row += 1 }
          if row.isMultiple(of: 4096) { try Task.checkCancellation() }
          let offset = lines.starts[row]
          let marker = bytes[offset]
          switch part.format {
          case .added, .deleted, .untracked:
            if part.format == .untracked && marker != 43 { continue }
            guard let n = Int32(exactly: row - first + 1) else { continue }
            numbers[row] = part.format == .deleted ? -n : n
          case .git, .unified:
            if marker == 64 {
              hunk = Hunk(lines[row])
              continue
            }
            if let number = hunk?.number(marker) {
              numbers[row] = number
            } else {
              hunk = nil
              if part.format == .git, marker >= 128 {
                let label = lines[row]
                if label == "已暂存" || label == "未暂存" { name = label }
              }
              continue
            }
          }
          if numbers[row] != 0, sections.last.map({ $0.start < first || $0.name != name }) ?? true {
            sections.append(Section(start: row, part: part, name: name))
          }
        }
      }
    }
  }

  func target(_ lines: DiffLines, row: Int, source: String?) -> DiffReviewTarget? {
    guard numbers.indices.contains(row), numbers[row] != 0 else { return nil }
    var low = 0, high = sections.count
    while low < high {
      let mid = (low + high) / 2
      if sections[mid].start <= row { low = mid + 1 } else { high = mid }
    }
    guard low > 0 else { return nil }
    let section = sections[low - 1]
    let deleted = numbers[row] < 0
    let part = section.part
    let sign = part.format == .added ? "+" : part.format == .deleted ? "-" : ""
    let path = deleted && section.name != "未暂存" ? part.oldPath ?? part.path : part.path
    return DiffReviewTarget(path: path, line: abs(Int(numbers[row])), isDeletion: deleted,
      excerpt: sign + (source ?? lines[row]), section: section.name, event: part.event)
  }
}

// A turn patch is a complete replacement. Index its Git sections once, without
// consulting the worktree (which can also contain unrelated local changes).
struct TurnPatch: Sendable {
  struct File: Identifiable, Sendable {
    let id: Int
    var path: String
    var oldPath: String?
    var added = 0
    var removed = 0
  }
  let id = UUID()
  let lines: DiffLines
  let files: [File]
  let added: Int
  let removed: Int

  init(_ text: String) throws {
    var lines = try DiffLines(text)
    var source = lines.source
    let files = try source.withUTF8 { bytes -> [File] in
      var files = [File]()
      var inHunk = false
      for row in lines.indices {
        if row.isMultiple(of: 4096) { try Task.checkCancellation() }
        let offset = lines.starts[row]
        guard offset < bytes.count else { break }
        let byte = bytes[offset]
        if byte == UInt8(ascii: "d"), bytes[offset...].starts(with: "diff --git ".utf8) {
          let header = lines[row]
          let path = header.range(of: " b/").map { String(header[$0.upperBound...]) }
          files.append(File(id: row, path: displayDiffPath(path ?? String(header.dropFirst("diff --git ".count)))))
          inHunk = false
        } else if files.isEmpty {
          // Still allow viewing and copying an unrecognized patch verbatim.
          return []
        } else if inHunk {
          // Inside a hunk even +++ and --- are content, not file headers.
          if byte == UInt8(ascii: "+") { files[files.count - 1].added += 1 }
          if byte == UInt8(ascii: "-") { files[files.count - 1].removed += 1 }
        } else if bytes[offset...].starts(with: "@@ ".utf8) {
          inHunk = true
        } else {
          let line = lines[row]
          if let path = Self.headerPath(line) {
            files[files.count - 1].path = displayDiffPath(path)
            if line.hasPrefix("--- ") { files[files.count - 1].oldPath = displayDiffPath(path) }
          }
        }
      }
      return files
    }
    self.files = files
    let ranges = files.indices.map { i in
      let file = files[i]
      let end = i + 1 < files.count ? lines.starts[files[i+1].id] : lines.source.utf8.count
      return DiffReviewInput.Part(path: file.path, oldPath: file.oldPath,
        bytes: lines.starts[file.id]..<end, format: .unified, section: "本轮差异")
    }
    try lines.setReview(DiffReviewInput(parts: ranges))
    self.lines = lines
    added = files.reduce(0) { $0 + $1.added }
    removed = files.reduce(0) { $0 + $1.removed }
  }

  private static func headerPath(_ line: String) -> String? {
    guard let prefix = ["--- ", "+++ ", "rename to ", "copy to "].first(where: { line.hasPrefix($0) }) else {
      return nil
    }
    var path = String(line.dropFirst(prefix.count).prefix { $0 != "\t" })
    if path == "/dev/null" { return nil }
    // Git can quote non-ASCII filenames as octal UTF-8. Keep unusual escape
    // sequences literal rather than injecting controls into the file list.
    if path.hasPrefix("\""), path.hasSuffix("\"") {
      var input = path.utf8.dropFirst().dropLast()
      var bytes = [UInt8]()
      while let first = input.popFirst() {
        if first == UInt8(ascii: "\\"), input.count >= 3,
          let byte = UInt8(String(decoding: input.prefix(3), as: UTF8.self), radix: 8) {
          bytes.append(byte)
          input = input.dropFirst(3)
        } else { bytes.append(first) }
      }
      path = SourceText.validUTF8(bytes) ?? path
    }
    if (prefix == "--- " && path.hasPrefix("a/")) || (prefix == "+++ " && path.hasPrefix("b/")) {
      path.removeFirst(2)
    }
    return path
  }

  func rows(for index: Int) -> Range<Int> {
    guard files.indices.contains(index) else { return lines.indices }
    let end = index + 1 < files.count ? files[index + 1].id : lines.indices.endIndex
    return files[index].id..<end
  }

  func text(for index: Int) -> String {
    guard files.indices.contains(index) else { return lines.source }
    let rows = rows(for: index)
    var source = lines.source
    return source.withUTF8 { bytes in
      let end = rows.upperBound < lines.starts.count ? lines.starts[rows.upperBound] : bytes.count
      return String(decoding: bytes[lines.starts[rows.lowerBound]..<end], as: UTF8.self)
    }
  }
}

struct BrowserRequest: Hashable, Sendable {
  let root: URL
  let directory: URL
  let file: URL?
  let revision: Int
  var target: URL { file ?? directory }
}

// Keep previews, directory listings and errors tied to the exact item
// they describe, including the frame before SwiftUI cancels an old task.
struct BrowserPreview: Sendable {
  let id = UUID()
  let request: BrowserRequest
  var entries: [ProjectEntry] = []
  var content: String?
  var error = ""
  var filtered: (query: String, items: [ProjectEntry])?

  func matching(_ key: BrowserRequest) -> Self? { request == key ? self : nil }

  func visible(_ query: String) -> [ProjectEntry]? {
    if query.isEmpty { return entries }
    return filtered?.query == query ? filtered?.items : nil
  }

  func matches(_ query: String) throws -> [ProjectEntry] {
    try entries.filter {
      try Task.checkCancellation()
      return $0.name.localizedCaseInsensitiveContains(query)
    }
  }
}

#if !PROJECT_READER_TEST
import ImageIO
import SwiftUI

#if LIVE
  @testable import TandemCore
#endif

#if LEGACY_INSPECTOR
  enum InspectorTab: String, CaseIterable {
    case activity = "动态"
    case files = "文件"
    case diff = "差异"
  }
#endif
extension InspectorTab {
  var icon: String {
    switch self {
    case .activity: "waveform.path.ecg"
    case .files: "doc.text"
    case .diff: "plus.forwardslash.minus"
    }
  }
}

struct InspectorButtons: View {
  @Binding var selection: InspectorTab?
  private var glass = GlassMode()
  private var motion = InterfaceMotion()
  var body: some View {
    Group {
      if #available(macOS 26, *), glass.active {
        // Separate the two lenses when a pane opens, without resizing the header.
        GlassEffectContainer(spacing: 8) {
          HStack(spacing: selection == nil ? 4 : 12) {
            button(.activity).glassEffect(.regular.interactive(), in: Capsule())
            button(.files).glassEffect(.regular.interactive(), in: Capsule())
          }
          .padding(.horizontal, selection == nil ? 4 : 0)
        }
        .padding(.vertical, 3)
        .animation(motion.panel, value: selection == nil)
      } else {
        HStack(spacing: 2) {
          button(.activity)
          Divider().frame(height: 16).opacity(selection == nil ? 0.8 : 0)
          button(.files)
        }
        .padding(3)
        .background { ChromeSurface(Capsule()) }
      }
    }.fixedSize()
    .contextMenu { Button("查看 Git 差异") { selection = .diff } }
  }

  private func button(_ tab: InspectorTab) -> some View {
    let selected = selection == tab || (tab == .files && selection == .diff)
    return Button {
      selection = selected ? nil : tab
    } label: {
      HStack(spacing: 7) {
        Image(systemName: tab.icon).symbolRenderingMode(.monochrome)
        Text(verbatim: tab.rawValue)
      }
      .font(.system(size: 13, weight: .medium))
      .padding(.horizontal, 11).frame(height: 30)
      .foregroundStyle(selected ? Color.accentColor : Color(nsColor: .labelColor))
      .contentShape(Capsule())
      .modifier(ControlHighlight(shape: Capsule(), tint: selected ? .accentColor : .primary, selected: selected))
    }
    .buttonStyle(.plain)
    .accessibilityLabel(tab.rawValue)
    #if !LEGACY_INSPECTOR
      .help("\(tab.rawValue)  ⌥⌘\(tab.key)")
    #endif
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

#endif

// Propagate cancellation into directory reads and filters. A cancelled
// caller must not publish a result even if a filesystem call just finished.
func readProject<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
  try Task.checkCancellation()
  let work = Task.detached(priority: .userInitiated) {
    try Task.checkCancellation()
    return try operation()
  }
  let value = try await withTaskCancellationHandler {
    try await work.value
  } onCancel: { work.cancel() }
  try Task.checkCancellation()
  return value
}

struct GitChangeFilter: Equatable, Sendable {
  enum Scope: String, CaseIterable, Sendable {
    case all = "全部"
    case staged = "已暂存"
    case unstaged = "未暂存"
    case untracked = "未跟踪"
    case conflicts = "合并冲突"

    func includes(_ status: String) -> Bool {
      if self == .all { return true }
      if status == "??" { return self == .untracked }
      // Porcelain v1 uses two non-space letters for unmerged files too.
      // A normal MM, by contrast, belongs in both change lists.
      if Change.conflict(status) != nil { return self == .conflicts }
      guard status.utf8.count == 2, status != "!!" else { return false }
      return (self == .staged && status.first != " ") || (self == .unstaged && status.last != " ")
    }
  }
  var scope = Scope.all
  var query = ""
  var active: Bool { scope != .all || !query.isEmpty }
  func matches(_ changes: [Change]) throws -> [Change] {
    guard active else { return changes }
    return try changes.filter { change in
      try Task.checkCancellation()
      return scope.includes(change.status)
        && (query.isEmpty || change.path.localizedCaseInsensitiveContains(query)
          || change.originalPath?.localizedCaseInsensitiveContains(query) == true)
    }
  }

  // Prefer the same Git entry (a deletion can share its path with a
  // replacement). Follow a status change only for a single exact path.
  func refresh(_ selected: Change, in changes: [Change]) -> Change? {
    var candidate: Change?
    var ambiguous = false
    for change in changes {
      if change.id == selected.id { return change }
      guard change.readable, selected.readable, change.samePaths(as: selected) else { continue }
      if candidate != nil { ambiguous = true }
      candidate = change
    }
    guard !ambiguous, let candidate, scope.includes(candidate.status) else { return nil }
    return candidate
  }
}

struct ProjectEntry: Identifiable, Sendable {
  let url: URL
  let directory: Bool
  let name: String
  var id: URL { url }

  init(url: URL, directory: Bool) {
    self.url = url
    self.directory = directory
    name = url.lastPathComponent
  }
}
struct Change: Identifiable, Sendable {
  let path: String, status: String
  let originalPath: String?
  let id: Data
  let readable: Bool

  // In an unmerged entry the columns describe the two sides of the merge.
  static func conflict(_ status: String) -> String? {
    switch status {
    case "DD": "双方删除"
    case "AU": "我方新增"
    case "UD": "对方删除"
    case "UA": "对方新增"
    case "DU": "我方删除"
    case "AA": "双方新增"
    case "UU": "双方修改"
    default: nil
    }
  }

  func samePaths(as other: Self) -> Bool {
    // Strip only the two status bytes. Compare both names byte for byte.
    id.dropFirst(2) == other.id.dropFirst(2)
  }
  var displayPath: String {
    guard let originalPath else { return displayDiffPath(path) }
    return displayDiffPath(originalPath) + " → " + displayDiffPath(path)
  }

  init(path: String, status: String, originalPath: String? = nil) {
    self.init(bytes: Data(path.utf8), status: status, original: originalPath.map { Data($0.utf8) })
  }
  fileprivate init(bytes: Data, status: String, original: Data?) {
    var valid = true
    func name(_ raw: Data) -> String {
      if let text = SourceText.validUTF8(raw) { return text }
      valid = false
      return String(decoding: raw, as: UTF8.self) + "（文件名不是 UTF-8）"
    }
    path = name(bytes)
    originalPath = original.map(name)
    self.status = status
    readable = valid
    // Git can list a staged deletion and an untracked file at the same
    // path. It also distinguishes canonically equivalent spellings.
    var identity = Data(status.utf8) + bytes
    if let original {
      identity.append(0)
      identity.append(original)
    }
    id = identity
  }
}
enum ProjectReader {
  static func local(_ path: String, root: URL, includingRoot: Bool = false) -> URL? {
    let base = root.standardizedFileURL.resolvingSymlinksInPath()
    let file = URL(
      fileURLWithPath: path, relativeTo: base.appendingPathComponent("", isDirectory: true)
    ).standardizedFileURL.resolvingSymlinksInPath()
    if includingRoot, file.path.utf8.elementsEqual(base.path.utf8) { return base }
    return isDescendant(file.path, of: base.path) ? file : nil
  }
  private static func isDescendant(_ path: String, of root: String) -> Bool {
    // A combining mark can join the slash into one Character, and two
    // distinct directory names can compare equal as Swift strings.
    guard root.utf8.first == UInt8(ascii: "/") else { return false }
    let prefix = root == "/" ? "/" : root + "/"
    return path.utf8.starts(with: prefix.utf8)
  }
  // The browser starts at a resolved root. A listed item or its parent
  // may have become a symlink since the last directory refresh.
  static func canBrowse(_ url: URL, root: URL) -> Bool {
    let path = url.path
    guard url.isFileURL, path.utf8.elementsEqual(root.path.utf8) || isDescendant(path, of: root.path),
      url.resolvingSymlinksInPath().path.utf8.elementsEqual(path.utf8) else { return false }
    return FileManager.default.fileExists(atPath: path)
  }
  static func entries(_ dir: URL, previous: [ProjectEntry] = []) throws -> [ProjectEntry] {
    try Task.checkCancellation()
    let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
    let items = try FileManager.default.contentsOfDirectory(
      at: dir, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
    )
    .compactMap { url -> ProjectEntry? in
      try Task.checkCancellation()
      guard let a = try? url.resourceValues(forKeys: keys), a.isSymbolicLink != true,
        a.isDirectory == true || a.isRegularFile == true
      else { return nil }
      // Directory enumeration can spell the same parent as /private/var instead of /var.
      // Keep the checked root's spelling without following a replacement symlink.
      let directory = a.isDirectory == true
      let child = dir.appendingPathComponent(url.lastPathComponent, isDirectory: directory)
      return ProjectEntry(url: child, directory: directory)
    }
    // Use the last order as a starting point with fresh URLs and metadata.
    // Equal names follow the current enumeration.
    var order = Array(items.indices)
    if !previous.isEmpty {
      var index = [URL: Int]()
      for i in order {
        try Task.checkCancellation()
        index[items[i].url] = i
      }
      if index.count == items.count {
        order = try previous.compactMap {
          try Task.checkCancellation()
          return index.removeValue(forKey: $0.url)
        }
        order.append(contentsOf: index.values)
      }
    }
    try order.sort { i, j in
      try Task.checkCancellation()
      let a = items[i], b = items[j]
      if a.directory != b.directory { return a.directory }
      let comparison = a.name.localizedStandardCompare(b.name)
      return comparison == .orderedSame ? i < j : comparison == .orderedAscending
    }
    return order.map { items[$0] }
  }
  static func text(_ file: URL) throws -> String {
    guard file.isFileURL else { throw Issue("无法预览这个文件") }
    return try preview(file.path, addition: false)
  }
  static func document(_ url: URL, root: URL) throws -> String {
    let maximumMiB = ["html", "htm"].contains(url.pathExtension.lowercased()) ? 8 : 1
    let data = try documentBytes(url, root: root, maximumMiB: maximumMiB)
    let text = try decodePreview(data)
    try Task.checkCancellation()
    return text
  }
  static func widget(at path: String, requiringPrefix prefix: String? = nil) throws -> String? {
    try Task.checkCancellation()
    let limit = 1 << 20
    return try withFile(path) { handle, info in
      guard info.st_nlink == 1, info.st_size > 0, info.st_size <= limit else { throw Issue("无法读取交互预览") }
      // Probe only the header of a manual preview. Keep exactly those bytes in
      // the document, even if the path or the file is replaced during the read.
      var data = Data()
      if let prefix {
        guard let header = try handle.read(upToCount: prefix.utf8.count),
          header.elementsEqual(prefix.utf8) else { return nil }
        data = header
      }
      try Task.checkCancellation()
      if let rest = try handle.read(upToCount: limit + 1 - data.count) { data.append(rest) }
      guard data.count == info.st_size, let fragment = SourceText.validUTF8(data),
        !fragment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { throw Issue("无法读取交互预览") }
      return fragment
    }
  }
  static func pdf(_ url: URL, root: URL) throws -> Data {
    let data = try documentBytes(url, root: root, maximumMiB: 32)
    guard data.starts(with: "%PDF-".utf8) else { throw Issue("无效的 PDF 文件") }
    return data
  }
  // The click resolved both URLs before presenting the sheet. Open the saved
  // path directly so a symlink added since then cannot redirect the read.
  private static func documentBytes(_ url: URL, root: URL, maximumMiB: Int) throws -> Data {
    try Task.checkCancellation()
    let path = url.path
    guard url.isFileURL, url.host() == nil, root.isFileURL, root.host() == nil,
      isDescendant(path, of: root.path) else { throw Issue("文件不在当前目录内") }
    let limit = maximumMiB * 1024 * 1024
    let tooLarge = Issue("文件过大，最多可预览 \(maximumMiB) MB")
    return try withFile(path) { handle, info in
      guard info.st_size <= limit else { throw tooLarge }
      var data = Data()
      while data.count <= limit {
        try Task.checkCancellation()
        let amount = min(256 * 1024, limit + 1 - data.count)
        guard let chunk = try handle.read(upToCount: amount), !chunk.isEmpty else { break }
        data.append(chunk)
      }
      guard data.count <= limit else { throw tooLarge }
      try Task.checkCancellation()
      return data
    }
  }
  // The project root was resolved when selected. Open each component
  // relative to the last checked directory, even if a listing is stale.
  private static func withFile<Value>(_ path: String, link: ((String) -> Value)? = nil,
    _ read: (FileHandle, stat) throws -> Value) throws -> Value
  {
    let slash = UInt8(ascii: "/")
    let parts = path.utf8.split(separator: slash).map { String(decoding: $0, as: UTF8.self) }
    guard path.utf8.first == slash, let name = parts.last, !parts.contains(".."), !path.utf8.contains(0)
    else { throw Issue("文件不在当前目录内") }
    #if os(macOS)
      // Foundation shortens /private/var and /private/tmp even after resolving
      // symlinks. Expand only the system aliases, never links inside a project.
      var directories = Array(parts.dropLast())
      if let first = directories.first, ["var", "tmp", "etc"].contains(first),
        (try? FileManager.default.destinationOfSymbolicLink(atPath: "/" + first)) == "private/" + first
      {
        directories.insert("private", at: 0)
      }
    #else
      let directories = parts.dropLast()
    #endif
    let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
    var dir = open("/", flags | O_DIRECTORY)
    guard dir >= 0 else { throw Issue("无法打开目录") }
    defer { close(dir) }
    for part in directories {
      let next = openat(dir, part, flags | O_DIRECTORY)
      guard next >= 0 else { throw Issue("目录不可用或已变为符号链接，请刷新") }
      close(dir)
      dir = next
    }
    let fd = openat(dir, name, flags)
    if fd < 0, errno == ELOOP, let link {
      // Git records the link text, never the destination's contents.
      var bytes = [CChar](repeating: 0, count: Int(PATH_MAX))
      let n = readlinkat(dir, name, &bytes, Int(PATH_MAX))
      guard n > 0, n < bytes.count,
        let target = SourceText.validUTF8(bytes.prefix(n).map { UInt8(bitPattern: $0) })
      else { throw Issue("无法预览此符号链接") }
      return link(target)
    }
    guard fd >= 0 else { throw Issue("无法打开文件，请刷新") }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
    else { throw Issue("无法预览这个文件") }
    return try read(handle, info)
  }

  static let pictureLimit = 32_000_000
  static func picture(_ file: URL) throws -> (data: Data, key: String) {
    guard file.isFileURL else { throw Issue("无法读取图片") }
    try Task.checkCancellation()
    return try withFile(file.path) { handle, info in
      guard info.st_size > 0 else { throw Issue("图片文件为空") }
      guard info.st_size < pictureLimit else { throw Issue("图片过大") }
      let size = Int(info.st_size)
      var data = Data()
      data.reserveCapacity(size)
      // Editors can preserve size and modification time. Data.hashValue
      // can sample only a prefix, so include every byte in the thumbnail key.
      var hash = Hasher()
      while data.count < size {
        try Task.checkCancellation()
        let amount = min(512 * 1024, size - data.count)
        guard let chunk = try handle.read(upToCount: amount), !chunk.isEmpty
        else { throw Issue("图片已变化，请重试") }
        chunk.withUnsafeBytes { hash.combine(bytes: $0) }
        data.append(chunk)
      }
      var current = stat()
      guard data.count == size, fstat(handle.fileDescriptor, &current) == 0,
        current.st_size == info.st_size
      else { throw Issue("图片已变化，请重试") }
      func same(_ a: timespec, _ b: timespec) -> Bool {
        a.tv_sec == b.tv_sec && a.tv_nsec == b.tv_nsec
      }
      #if canImport(Darwin)
        let stable = same(info.st_mtimespec, current.st_mtimespec)
          && same(info.st_ctimespec, current.st_ctimespec)
      #else
        let stable = same(info.st_mtim, current.st_mtim) && same(info.st_ctim, current.st_ctim)
      #endif
      guard stable else { throw Issue("图片已变化，请重试") }
      try Task.checkCancellation()
      return (data, "picture\0" + file.path + "\0" + String(hash.finalize()))
    }
  }

  private static func preview(_ path: String, addition: Bool) throws -> String {
    try withFile(path, link: addition ? { "符号链接 → " + String(reflecting: $0) } : nil) { handle, _ in
      try preview(handle, addition: addition)
    }
  }
  private static func preview(_ handle: FileHandle, addition: Bool) throws -> String {
    let limit = 256 * 1024
    let data = try handle.read(upToCount: limit + 1) ?? Data()
    var text = try decodePreview(data, truncatedAt: limit)
    if addition {
      if data.isEmpty { return "空文件" }
      // Treat only LF and CRLF as row boundaries, just like Git and DiffLines.
      let lines = try DiffLines(text)
      let rows = lines.indices.dropLast(text.utf8.last == 10 ? 1 : 0)
      text = rows.map { "+" + lines[$0] }.joined(separator: "\n")
    }
    return text + (data.count > limit ? "\n… 已截取前 256 KB" : "")
  }
  private static func decodePreview(_ data: Data, truncatedAt limit: Int? = nil) throws -> String {
    let little = data.starts(with: [0xff, 0xfe])
    let utf16 = little || data.starts(with: [0xfe, 0xff])
    var end = data.count
    if let limit, end > limit {
      end = limit
      // Do not cut a UTF-8 scalar or a UTF-16 surrogate pair in half.
      if utf16 {
        if (0xd8...0xdb).contains(data[end - (little ? 1 : 2)]) { end -= 2 }
      } else {
        while end > limit - 3 && data[end] & 0xc0 == 0x80 { end -= 1 }
      }
    }
    let start = data.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0
    guard !utf16 || end.isMultiple(of: 2),
      let text = String(data: data.prefix(end).dropFirst(start), encoding: utf16 ? .utf16 : .utf8),
      !text.utf8.contains(0) else { throw Issue("二进制文件或不支持的文本编码，无法预览") }
    return text
  }
  static func git(_ root: URL, _ args: [String]) throws -> String {
    var data = Data()
    try readGit(root, args) { data.append($0) }
    guard let result = SourceText.validUTF8(data) else {
      throw Issue("Git 输出不是 UTF-8，请在 Git 客户端中查看")
    }
    return result
  }
  private static func readGit(_ root: URL, _ args: [String], statusLimit: Int? = nil,
    receive: (Data) throws -> Void) throws
  {
    try Task.checkCancellation()
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments =
      [
        "--no-pager", "--literal-pathspecs", "-c", "core.fsmonitor=false", "-c",
        "core.quotePath=false",
      ] + args
    process.currentDirectoryURL = root
    process.environment = [
      "PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "GIT_OPTIONAL_LOCKS": "0",
      "GIT_TERMINAL_PROMPT": "0", "LC_ALL": "C", "GIT_NO_LAZY_FETCH": "1",
    ]
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    try process.run()
    let reader = pipe.fileHandleForReading
    defer {
      try? reader.close()
      if process.isRunning { process.terminate() }
    }
    let limit = statusLimit ?? 2_000_000
    var bytes = 0
    var deadline: ContinuousClock.Instant?
    var event = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
    var buffer = [UInt8](repeating: 0, count: 65536)
    while true {
      try Task.checkCancellation()
      if let deadline, .now >= deadline { throw Issue("改动过多，统计超时，请在 Git 客户端中查看") }
      let ready = poll(&event, 1, 100)
      if ready == 0 || (ready < 0 && (errno == EINTR || errno == EAGAIN)) { continue }
      guard ready > 0 else { throw Issue("无法读取 Git 输出") }
      // poll only promises some bytes. FileHandle can keep reading until
      // its buffer fills, delaying cancellation if Git stalls after a write.
      let count = read(reader.fileDescriptor, &buffer, buffer.count)
      if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
      guard count >= 0 else { throw Issue("无法读取 Git 输出") }
      guard count > 0 else { break }
      bytes += count
      if bytes > limit {
        guard statusLimit != nil else { throw Issue("差异过大，请在 Git 客户端中查看") }
        if deadline == nil { deadline = .now + .seconds(2) }
      }
      try receive(Data(bytes: buffer, count: count))
    }
    while process.isRunning {
      try Task.checkCancellation()
      Thread.sleep(forTimeInterval: 0.005)
    }
    guard process.terminationStatus == 0 else { throw Issue("没有可读取的 Git 工作区，或 Git 命令执行失败。") }
  }
  static func changes(_ root: URL, limit: Int = 2_000_000) throws -> (items: [Change], total: Int) {
    let prefix = try git(root, ["rev-parse", "--show-prefix"]).utf8.dropLast()
    let args = ["-c", "status.renames=true", "-c", "diff.renames=true", "status",
      "--porcelain=v1", "-z", "--find-renames", "--untracked-files=all", "--", "."]
    var items = [Change]()
    var pending = Data()
    var total = 0, consumed = 0
    try readGit(root, args, statusLimit: limit) { chunk in
      // Porcelain -z emits destination first, then source. A pipe read
      // or display limit can split either name. Count only whole entries.
      pending.append(chunk)
      var start = 0
      while let end = pending[start...].firstIndex(of: 0) {
        try Task.checkCancellation()
        let field = pending[start..<end]
        let status = String(decoding: field.prefix(2), as: UTF8.self)
        let file = field.dropFirst(3)
        var next = end + 1
        var source: Data?
        if status.contains("R") || status.contains("C") {
          guard let last = pending[next...].firstIndex(of: 0) else { break }
          source = pending[next..<last]
          next = last + 1
        }
        guard file.count > prefix.count, file.starts(with: prefix),
          source.map({ $0.count > prefix.count && $0.starts(with: prefix) }) != false
        else { throw Issue("项目目录已变化，请刷新") }
        if consumed + next <= limit {
          items.append(Change(bytes: file.dropFirst(prefix.count), status: status,
            original: source?.dropFirst(prefix.count)))
        }
        total += 1
        start = next
      }
      consumed += start
      pending = Data(pending[start...])
    }
    guard pending.isEmpty else { throw Issue("Git 状态不完整，请刷新") }
    guard total == 0 || !items.isEmpty else { throw Issue("工作区有 \(total) 项改动，请在 Git 客户端中查看") }
    return (items, total)
  }
  static func patch(_ root: URL, _ change: Change) throws -> String {
    guard change.readable else { throw Issue("文件名不是 UTF-8，请在 Git 客户端中查看") }
    let slash = UInt8(ascii: "/")
    let directory = change.status == "??" && change.path.utf8.last == slash
    for path in [change.path, change.originalPath].compactMap({ $0 }) {
      var parts = path.utf8.split(separator: slash, omittingEmptySubsequences: false)
      if directory && parts.last?.isEmpty == true { parts.removeLast() }
      guard !parts.isEmpty, !path.utf8.contains(0), parts.allSatisfy({
        !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8)
      }) else { throw Issue("文件不在当前目录内") }
    }
    if directory { throw Issue("Git 将此目录列为未跟踪。可用“选择仓库”查看目录内的改动。") }
    if change.status == "??" {
      return try preview(root.path + "/" + change.path, addition: true)
    }
    let flags = ["diff", "--no-ext-diff", "--no-textconv", "--no-color"]
    // Even a literal Git pathspec recurses into a replacement directory.
    // Keep the exact name and exclude everything deeper. A trailing slash
    // on a literal exclusion would match a submodule itself as well.
    let depth = change.path.utf8.split(separator: slash).count
    let deeper = ":(exclude,glob)" + String(repeating: "*/", count: depth) + "**"
    let exact = ["--", ":(literal)" + change.path, deeper]
    let fileDiff = ["--no-literal-pathspecs"] + flags + ["--no-renames"]
    if let reason = Change.conflict(change.status) {
      // Show one combined diff. A resolution staged before the next
      // refresh must not appear here as an outstanding conflict.
      let delta = try git(root, fileDiff + ["-c", "--diff-filter=U", "--ignore-submodules=none"] + exact)
      return delta.isEmpty ? "文件状态已改变，请刷新。" : "合并冲突 · " + reason + "\n" + delta
    }
    var output = [String]()
    for cached in [true, false] {
      let status = cached ? change.status.first : change.status.last
      // A rename in the other column may be a separate row with this
      // path as its source. Do not preview that move as a deletion.
      guard status != " " else { continue }
      let mode = cached ? "--cached" : "--ignore-submodules=none"
      let delta: String
      if status == "R", let source = change.originalPath {
        // Check the exact pair from the same diff. The old path may have
        // been recreated or the rename undone since the last refresh.
        let raw = try git(root, flags + [mode, "--relative", "--find-renames",
          "--diff-filter=R", "--raw", "-z", "-p", "--", source, change.path])
        let parts = raw.utf8.split(separator: 0, maxSplits: 4, omittingEmptySubsequences: false)
        guard parts.count == 5, parts[1].elementsEqual(source.utf8),
          parts[2].elementsEqual(change.path.utf8), parts[3].isEmpty
        else { return "文件状态已改变，请刷新。" }
        delta = String(decoding: parts[4], as: UTF8.self)
      } else {
        delta = try git(root, fileDiff + [mode] + exact)
      }
      if !delta.isEmpty { output.append((cached ? "已暂存" : "未暂存") + "\n" + delta) }
    }
    return output.isEmpty ? "文件状态已改变，请刷新。" : output.joined(separator: "\n")
  }
}

// One task per ephemeral session. Only its serial delegate queue accesses
// the body. Stop accepting bytes before appending a chunk over the limit.
final class PictureDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private let output: AsyncThrowingStream<Data, Error>.Continuation
  private var body: Data?
  private init(_ output: AsyncThrowingStream<Data, Error>.Continuation) { self.output = output }

  static func read(_ url: URL, configuration: URLSessionConfiguration = .ephemeral) async throws -> Data {
    try Task.checkCancellation()
    let (result, output) = AsyncThrowingStream<Data, Error>.makeStream()
    let session = URLSession(configuration: configuration, delegate: PictureDownload(output), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    session.dataTask(with: url).resume()
    for try await data in result {
      try Task.checkCancellation()
      return data
    }
    throw CancellationError()
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void)
  {
    guard response.mimeType?.hasPrefix("image/") == true else {
      output.finish(throwing: Issue("无效图片"))
      completionHandler(.cancel)
      return
    }
    guard response.expectedContentLength < ProjectReader.pictureLimit else {
      output.finish(throwing: Issue("图片过大"))
      completionHandler(.cancel)
      return
    }
    body = Data()
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
    guard let size = body?.count else { return }
    guard chunk.count < ProjectReader.pictureLimit - size else {
      body = nil
      output.finish(throwing: Issue("图片过大"))
      dataTask.cancel()
      return
    }
    body?.append(chunk)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if let error { output.finish(throwing: error) }
    else if let body, !body.isEmpty { output.yield(body); output.finish() }
    else { output.finish(throwing: Issue("无效图片")) }
    body = nil
  }
}

#if !PROJECT_READER_TEST || HISTORY_OFFLINE
// A fileChange item can span several files. The core has already joined
// their paths and bodies, so preserve the event verbatim. A line in an
// added file can itself be a filename or even a complete unified diff.
struct FileChangeHistory: Sendable {
  struct Event: Identifiable, Sendable {
    struct ID: Hashable, Sendable {
      let item: String
      let snapshot: UUID?
      let index: Int
    }
    let id: ID
    let row: Line
  }

  struct Turn: Identifiable, Sendable {
    let id: String
    let prompt: String
    var events = [Event]()
  }

  let id = UUID()
  let turns: [Turn]

  init(_ lines: [Line]) throws {
    var prompts = [String: String]()
    var edits = [(turn: String, row: Line)]()
    var counts = [String: Int]()
    for (index, row) in lines.enumerated() {
      if index.isMultiple(of: 256) { try Task.checkCancellation() }
      if row.kind == .user, let turn = row.activityTurn, !turn.isEmpty {
        let key = String(turn)
        if prompts[key] == nil { prompts[key] = row.text }
      } else if let edit = Self.record(row) {
        edits.append((String(row.activityTurn ?? ""), edit))
        counts[edit.id, default: 0] += 1
      }
    }

    var groups = [Turn]()
    var indices = [String: Int]()
    for index in edits.indices.reversed() {
      if index.isMultiple(of: 256) { try Task.checkCancellation() }
      let (turn, row) = edits[index]
      let group = indices[turn] ?? groups.count
      if group == groups.count {
        indices[turn] = group
        let prompt = prompts[turn]?.prefix(96).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        groups.append(Turn(id: turn, prompt: prompt ?? ""))
      }
      // Missing or repeated IDs cannot carry selection across a replacement.
      let ambiguous = counts[row.id] != 1 || row.id.isEmpty || row.id.hasSuffix("/")
      groups[group].events.append(Event(
        id: .init(item: row.id, snapshot: ambiguous ? id : nil, index: ambiguous ? index : 0), row: row))
    }
    // Show the most recent turn first and keep edit execution order within it.
    for index in groups.indices { groups[index].events.reverse() }
    turns = groups
  }

  fileprivate static func record(_ row: Line) -> Line? {
    guard row.kind == .tool, row.activityKind == .edit,
      row.label == "文件变更" || row.label.hasPrefix("文件变更 · ") else { return nil }
    #if !LEGACY_ACTIVITY
      // When an empty change list reuses an item ID, the core may keep the
      // previous text. A paths-only payload has no diff body of its own.
      let paths = row.activity?.paths ?? []
      let pathBytes = paths.reduce(-1) { $0 + $1.utf8.count + 2 }
      if paths.isEmpty || row.text.utf8.count == pathBytes {
        var empty = row
        empty.text = ""
        return empty
      }
    #endif
    return row
  }

  func matching(_ query: String) throws -> [Turn] {
    guard !query.isEmpty else { return turns }
    var result = [Turn]()
    for turn in turns {
      let events = try turn.events.filter { event in
        try Task.checkCancellation()
        let row = event.row
        return row.label.localizedCaseInsensitiveContains(query)
          || row.activity?.paths.contains { $0.localizedCaseInsensitiveContains(query) } == true
          || row.activityTitle.localizedCaseInsensitiveContains(query)
          || row.text.localizedCaseInsensitiveContains(query)
      }
      if !events.isEmpty { result.append(Turn(id: turn.id, prompt: turn.prompt, events: events)) }
    }
    return result
  }
}

// A mounted reply keeps only its own completed edits. Never retain a slice
// of the transcript or ask Git about the state of the working directory.
struct ReplyChanges: Equatable, Sendable {
  let turn: String
  let patch: String?
  private let events: [Line]

  static func eligible(_ row: Line) -> Bool {
    guard row.kind == .tool, let activity = row.activity,
      activity.kind == .edit, activity.state == .done else { return false }
    #if LEGACY_FILE_EDITS || LEGACY_ACTIVITY
      return !activity.paths.isEmpty && FileChangeHistory.record(row)?.text.isEmpty == false
    #else
      return !activity.fileEdits.isEmpty
    #endif
  }

  static func eligible(patch: String?) -> Bool {
    guard let patch else { return false }
    let marker = "diff --git ".utf8
    guard patch.utf8.starts(with: marker) else { return false }
    // Bound the fast check to the first header. Never scan the body while
    // projecting a transcript or treat a malformed header as a replacement.
    let header = patch.utf8.dropFirst(marker.count).prefix(16_384).prefix { $0 != 10 && $0 != 13 }
    return header.split(separator: 32, maxSplits: 1).count == 2
  }

  static func collect(_ lines: ArraySlice<Line>, turn: String, patch: String?) -> Self? {
    guard !turn.isEmpty else { return nil }
    if eligible(patch: patch) { return Self(turn: turn, patch: patch, events: []) }
    let events = lines.filter { eligible($0) && $0.activityTurn?.utf8.elementsEqual(turn.utf8) == true }
    return events.isEmpty ? nil : Self(turn: turn, patch: nil, events: events)
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    SourceText.identical(lhs.turn, rhs.turn) && SourceText.identical(lhs.patch ?? "", rhs.patch ?? "")
      && lhs.events.elementsEqual(rhs.events) {
        SourceText.identical($0.id, $1.id) && $0.activity == $1.activity && SourceText.identical($0.text, $1.text)
      }
  }

  struct Index: Sendable {
    let id = UUID()
    let patch: TurnPatch?
    var files: [TurnPatch.File]
    var added: Int
    var removed: Int
    fileprivate var steps = [Step]()

    init(_ patch: TurnPatch? = nil) {
      self.patch = patch
      files = patch?.files ?? []
      added = patch?.added ?? 0
      removed = patch?.removed ?? 0
    }

    fileprivate struct Step: Sendable {
      let files: [Int]
      let text: String
      let path: String?
      let body: Range<Int>?
      let kind: String
      var destination: String?
    }

    struct Block: Sendable {
      let title: String
      let kind: String
      let lines: DiffLines
    }

    struct History: Sendable {
      let selection: Int
      let blocks: [Block]
      let copyText: String
    }

    // Index only the selected records, in execution order. Keep literal
    // add/delete bodies byte-exact for copying, even when they contain diffs.
    func history(for selection: Int) throws -> History {
      var blocks = [Block](), copy = ""
      for (number, step) in steps.enumerated() {
        try Task.checkCancellation()
        guard selection < 0 || step.files.contains(selection) else { continue }
        var body = step.text
        if let range = step.body {
          body = body.withUTF8 { String(decoding: $0[range], as: UTF8.self) }
        }
        let title = step.files.map { files[$0].path }.joined(separator: "、")
        let review = step.path.map {
          DiffReviewInput(parts: [DiffReviewInput.edit($0, step.kind, section: "本轮编辑 \(number + 1)",
            destination: step.destination)])
        }
        blocks.append(Block(title: title, kind: step.kind, lines: try DiffLines(body, review: review)))
        if blocks.count > 1 { copy += "\n" }
        if let path = step.path { copy += path + "\n" }
        copy += body
      }
      return History(selection: selection, blocks: blocks, copyText: copy)
    }
  }

  // Run off the main thread. Live patches are net changes. History is the
  // sum of completed edits, with one selector per byte-exact filename.
  func index() throws -> Index {
    if let patch { return try Index(TurnPatch(patch)) }
    var result = Index(), positions = [Data: Int]()
    func position(_ path: String) -> Int {
      let key = Data(path.utf8)
      if let i = positions[key] { return i }
      let i = result.files.count
      positions[key] = i
      result.files.append(.init(id: i, path: displayDiffPath(path)))
      return i
    }
    for row in events {
      try Task.checkCancellation()
      guard let activity = row.activity else { continue }
      #if LEGACY_FILE_EDITS || LEGACY_ACTIVITY
        // Old cores joined all bodies before crossing the UI boundary.
        // Keep multi-file events whole. Never guess individual line counts.
        let indices = activity.paths.map(position)
        result.added += activity.additions
        result.removed += activity.deletions
        result.steps.append(.init(files: indices, text: row.text, path: nil, body: nil, kind: ""))
      #else
        for edit in activity.fileEdits {
          guard edit.body.lowerBound >= 0, edit.body.upperBound <= row.text.utf8.count else { continue }
          let i = position(edit.reviewDestination ?? edit.path)
          result.files[i].added += edit.additions
          result.files[i].removed += edit.deletions
          result.added += edit.additions
          result.removed += edit.deletions
          result.steps.append(.init(files: [i], text: row.text, path: edit.path, body: edit.body, kind: edit.kind,
            destination: edit.reviewDestination))
        }
      #endif
    }
    return result
  }
}
#endif

#if !PROJECT_READER_TEST
struct ImageReference {
  let alt: String, path: String
  static func parse(_ line: String) -> Self? {
    // Avoid bridging a whole paragraph to NSString just to reject a non-image.
    guard let first = line.unicodeScalars.first,
      first == "!" || CharacterSet.whitespacesAndNewlines.contains(first) else { return nil }
    let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard s.hasPrefix("!["), s.last == ")", let middle = s.range(of: "](") else { return nil }
    // Only replace a standalone image. A second link or caption that also
    // ends in ")" must go through the ordinary inline Markdown renderer.
    let destination = s[middle.upperBound...].dropLast().trimmingCharacters(in: .whitespaces)
    let path: String
    if destination.first == "<" {
      guard destination.last == ">", !destination.dropLast().contains(">") else { return nil }
      path = String(destination.dropFirst().dropLast())
    } else {
      var depth = 0, escaped = false
      var value = ""
      for ch in destination {
        if escaped {
          if ch != "(" && ch != ")" && ch != "\\" { value.append("\\") }
          escaped = false
        } else if ch == "\\" {
          escaped = true
          continue
        } else if ch == "(" {
          depth += 1
        } else if ch == ")" {
          guard depth > 0 else { return nil }
          depth -= 1
        }
        value.append(ch)
      }
      guard depth == 0, !escaped else { return nil }
      path = value
    }
    guard !path.isEmpty else { return nil }
    return Self(alt: String(s[..<middle.lowerBound].dropFirst(2)), path: path)
  }
  func url(_ root: URL) -> URL? {
    if let u = URL(string: path), let scheme = u.scheme {
      if scheme == "https" { return u }
      guard u.isFileURL, u.host?.isEmpty != false else { return nil }
      return ProjectReader.local(u.path, root: root)
    }
    return ProjectReader.local(path.removingPercentEncoding ?? path, root: root)
  }
}

@MainActor enum ThumbnailStore {
  private static let cache: NSCache<NSString, NSImage> = {
    let store = NSCache<NSString, NSImage>()
    store.totalCostLimit = 48 * 1024 * 1024
    store.countLimit = 96
    return store
  }()
  static func lookup(_ key: String) -> NSImage? { cache.object(forKey: key as NSString) }
  static func decode(_ data: Data, key: String?, pixels: Int, priority: ScrollPriority? = nil) async -> NSImage? {
    if let key, let existing = lookup(key) { return existing }
    if let priority, priority.deferring {
      do { try await priority.waitForIdle() } catch { return nil }
      if let key, let existing = lookup(key) { return existing }
    }
    guard !Task.isCancelled else { return nil }
    let decoded = await Task.detached(priority: .utility) { () -> CGImage? in
      guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
      let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: pixels,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
      ]
      return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }.value
    guard let decoded, !Task.isCancelled else { return nil }
    let image = NSImage(cgImage: decoded, size: .zero)
    if let key {
      cache.setObject(image, forKey: key as NSString, cost: decoded.bytesPerRow * decoded.height)
    }
    return image
  }
}
struct ChatThumbnail: View {
  @Environment(\.feedPriority) private var priority
  let attachment: Attachment
  var fill = false
  @State private var image: NSImage?
  @State private var failed = false
  var body: some View {
    let key = attachment.id.uuidString
    Group {
      if let image = image ?? ThumbnailStore.lookup(key) {
        Image(nsImage: image).resizable().aspectRatio(contentMode: fill ? .fill : .fit)
      } else if failed {
        Image(systemName: "photo.badge.exclamationmark").accessibilityLabel("无法显示图片")
      } else {
        ProgressView().controlSize(.small).frame(width: 72, height: 56)
          .task(id: key) {
            let decoded = await ThumbnailStore.decode(attachment.data, key: key, pixels: 560, priority: priority)
            guard !Task.isCancelled else { return }
            image = decoded
            failed = decoded == nil
          }
      }
    }
  }
}

struct Picture: View {
  @Environment(\.feedPriority) private var priority
  let url: URL
  let alt: String
  var previewOnly = false
  @State private var image: NSImage?
  @State private var enlarged = false
  @State private var attempt = 0
  @State private var failure: String?
  private var name: String { alt.isEmpty ? url.lastPathComponent : alt }
  private func reload() {
    image = nil
    failure = nil
    attempt += 1
  }
  nonisolated static let extensions: Set<String> = [
    "jpg", "jpeg", "webp", "png", "gif", "bmp", "tif", "tiff", "heic", "avif",
  ]
  var body: some View {
    let request = attempt
    VStack(alignment: .leading, spacing: 0) {
      if previewOnly {
        ImagePreview(image: image, title: name, loading: image == nil && failure == nil, failure: failure)
      } else if let image {
        Button {
          enlarged = true
        } label: {
          Image(nsImage: image).resizable().scaledToFit()
            .frame(maxWidth: min(660, max(1, image.size.width)), maxHeight: 360)
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }.buttonStyle(.plain).help("放大 · " + alt).accessibilityLabel(alt.isEmpty ? "查看图片" : alt)
          .contextMenu {
            if url.isFileURL {
              Button("刷新图片", systemImage: "arrow.clockwise", action: reload)
              Button("在访达中显示", systemImage: "folder") {
                NSWorkspace.shared.activateFileViewerSelecting([url])
              }
            }
          }
          .sheet(isPresented: $enlarged) { ImagePreview(image: image, title: name) }
      } else if let failure {
        Button(action: reload) {
          Label(failure + " · " + name, systemImage: "arrow.clockwise")
        }.buttonStyle(.plain).foregroundStyle(.secondary)
          .help("点按重试").accessibilityLabel("重试加载图片 " + name)
      } else if !url.isFileURL && attempt == 0 {
        Button(action: reload) {
          Label("加载图片 · " + (url.host ?? alt), systemImage: "photo")
        }.help(url.absoluteString)
      } else {
        HStack {
          ProgressView().controlSize(.small)
          if !url.isFileURL {
            Button("取消加载") { attempt = 0 }.accessibilityLabel("取消加载图片")
          }
        }
      }
    }.onDisappear {
      if !url.isFileURL && image == nil { attempt = 0 }
    }.task(id: request) {
      guard !Task.isCancelled, request == attempt,
        url.isFileURL || (request > 0 && image == nil && failure == nil) else { return }
      do {
        let data: Data
        var cacheKey: String?
        let gate = request == 0 && !previewOnly ? priority : nil
        try await gate?.waitForIdle()
        if url.isFileURL {
          let file = try await readProject { [url] in try ProjectReader.picture(url) }
          data = file.data
          cacheKey = file.key
        } else {
          data = try await PictureDownload.read(url)
        }
        guard !Task.isCancelled, request == attempt else { return }
        let decoded = await ThumbnailStore.decode(data, key: cacheKey, pixels: 1800, priority: gate)
        try await gate?.waitForIdle()
        guard !Task.isCancelled, request == attempt else { return }
        image = decoded
        failure = decoded == nil ? "图片无法解码" : nil
      } catch {
        guard !Task.isCancelled, request == attempt else { return }
        image = nil
        failure = (error as? Issue)?.message ?? "无法显示图片"
      }
    }
  }
}

private struct DiffRequest: Equatable, Sendable {
  let text: String
  var review: DiffReviewInput?
  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.review == rhs.review && SourceText.identical(lhs.text, rhs.text)
  }
  func matches(_ lines: DiffLines) -> Bool {
    review == lines.review && SourceText.identical(text, lines.source)
  }
}

extension DiffReviewTarget {
  // The same path and line can appear verbatim in several turn sheets.
  // Keep the full turn as identity only, separate from the visible label.
  func inTurn(_ turn: Data?) -> Self {
    guard let turn, !turn.isEmpty, event == nil else { return self }
    var result = self
    result.event = .init(item: turn, snapshot: nil, index: 0)
    return result
  }

  var location: String {
    let labels = [section, isDeletion ? "删除前" : ""].filter { !$0.isEmpty }
    return "\(path):\(line)" + (labels.isEmpty ? "" : "（" + labels.joined(separator: " · ") + "）")
  }
}

// Views can disappear on a tab switch, patch replacement or pane dismissal.
// Keep just the selected lines and in-progress edit for the open chat.
@MainActor @Observable final class ReviewComments {
  private static let pending = NSMapTable<Chat, ReviewComments>(
    keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)

  static func forChat(_ chat: Chat) -> ReviewComments {
    if let current = pending.object(forKey: chat) {
      if current.matches(chat) { return current }
      current.expired = true
      pending.removeObject(forKey: chat)
    }
    let result = ReviewComments(chat)
    if !chat.ended { pending.setObject(result, forKey: chat) }
    return result
  }

  // Bind each field to its own edit. Late writes from a disappearing
  // TextField cannot overwrite the next comment, even on the same row.
  @MainActor @Observable final class Edit {
    let target: DiffReviewTarget
    var text: String
    init(target: DiffReviewTarget, text: String) {
      self.target = target
      self.text = text
    }
  }
  struct Note: Identifiable {
    let id: DiffReviewTarget
    var text: String
  }
  @ObservationIgnored private weak var owner: Chat?
  @ObservationIgnored private var expired = false
  private let session: String
  private let directory: String
  #if !LEGACY_SESSION_WRITER
    private let account: Int?
    private let needsLogin: Bool
  #endif
  private(set) var notes = [Note]()
  private(set) var edit: Edit?
  var editing: DiffReviewTarget? { edit?.target }
  var hasWork: Bool { edit != nil || !notes.isEmpty }
  var sheet: UUID?

  init(_ chat: Chat) {
    owner = chat
    session = chat.sessionID
    directory = chat.projectDirectory
    #if !LEGACY_SESSION_WRITER
      account = chat.meter?.account
      needsLogin = chat.requiresAccountConfirmation
    #endif
  }

  private func matches(_ chat: Chat) -> Bool {
    #if !LEGACY_SESSION_WRITER
      guard account == chat.meter?.account, needsLogin == chat.requiresAccountConfirmation else { return false }
    #endif
    return !expired && owner === chat && !chat.ended && SourceText.identical(session, chat.sessionID)
      && SourceText.identical(directory, chat.projectDirectory)
  }

  subscript(_ target: DiffReviewTarget) -> String? { notes.first { $0.id == target }?.text }

  func begin(_ target: DiffReviewTarget) {
    guard editing == nil else { return }
    edit = Edit(target: target, text: self[target] ?? "")
  }
  func cancel() { edit = nil }
  func save(_ text: String) {
    guard let editing, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    if let index = notes.firstIndex(where: { $0.id == editing }) { notes[index].text = text }
    else { notes.append(Note(id: editing, text: text)) }
    cancel()
  }
  func remove() {
    guard let editing else { return }
    notes.removeAll { $0.id == editing }
    cancel()
  }
  func discard() {
    notes.removeAll()
    cancel()
  }

  func addToDraft(in chat: Chat) -> Bool {
    guard editing == nil, !notes.isEmpty, matches(chat), chat.acceptsComposerInput else { return false }
    #if !LEGACY_SESSION_WRITER
      guard !chat.requiresAccountConfirmation, !chat.archiving else { return false }
    #endif
    let body = notes.enumerated().map { i, note in
      "\(i + 1). \(note.id.location)\n> \(note.id.excerpt)\n\(note.text)"
    }.joined(separator: "\n\n")
    var window = NSApp?.keyWindow
    while let parent = window?.sheetParent { window = parent }
    #if !LEGACY_WORKSPACE
      window = chat.workspace?.workspaceWindow ?? window
    #endif
    MessageTools.insertInDraft(Line(kind: .user, text: "代码批注\n\n" + body),
      quoted: false, chat: chat, window: window)
    discard()
    return true
  }
}

// Reserve the gutter once. Hover and keyboard focus only invalidate the
// local control, never the scroll view or the diff index.
private struct ReviewLine: ViewModifier {
  let target: DiffReviewTarget
  let comments: ReviewComments
  @State private var hovered = false
  @FocusState private var focused: Bool

  func body(content: Content) -> some View {
    let saved = comments[target]
    let selected = comments.editing == target
    let action = saved == nil ? "添加批注" : "编辑批注"
    let row = content.overlay(alignment: .topLeading) {
      Button { comments.begin(target) } label: {
        Image(systemName: saved == nil ? "plus.square.fill" : "text.bubble.fill")
          .font(.system(size: 15)).foregroundStyle(.tint)
          .opacity(hovered || focused || selected || saved != nil ? 1 : 0)
          .frame(width: 20, height: 18).contentShape(Rectangle())
      }.buttonStyle(.plain).focused($focused)
        .disabled(comments.editing != nil).textSelection(.disabled)
        .accessibilityIdentifier("review.line.\(target.isDeletion ? "old" : "new").\(target.path):\(target.line)")
        .accessibilityLabel(Text(verbatim: action + " " + target.location))
        .accessibilityValue(Text(verbatim: saved ?? ""))
        .help(saved ?? action)
    }
    .contentShape(Rectangle()).onHover { hovered = $0 }
    if let saved {
      VStack(alignment: .leading, spacing: 3) {
        row
        Button { comments.begin(target) } label: {
          Text(verbatim: saved).font(.callout).lineLimit(2)
            .multilineTextAlignment(.leading).frame(maxWidth: 260, alignment: .leading)
            .padding(.vertical, 5).padding(.horizontal, 8)
            .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 6))
        }.buttonStyle(.plain).textSelection(.disabled).disabled(comments.editing != nil)
          .accessibilityHint("编辑批注").padding(.leading, 22).padding(.bottom, 5)
      }
    } else { row }
  }
}

private struct DiffRow: View {
  let line: String
  let wrap: Bool
  let comments: ReviewComments?
  let target: DiffReviewTarget?

  var body: some View {
    let tint: Color =
      line.utf8.first == UInt8(ascii: "+")
      ? .green : line.utf8.first == UInt8(ascii: "-") ? .red : line.hasPrefix("@@") ? .blue : .clear
    let content = Text(verbatim: line.isEmpty ? " " : line).font(.system(size: 12, design: .monospaced))
      .fixedSize(horizontal: !wrap, vertical: true).padding(.horizontal, 6).padding(.vertical, 2)
      .frame(maxWidth: wrap ? .infinity : nil, alignment: .leading)
      .background(tint.opacity(0.16)).padding(.leading, comments == nil ? 0 : 22)
    if let comments, let target {
      content.modifier(ReviewLine(target: target, comments: comments))
    } else { content }
  }
}

struct DiffRows: View {
  let lines: DiffLines
  let rows: Range<Int>
  var wrap = false
  var sign = ""
  var turn: Data?
  @Environment(ReviewComments.self) private var comments: ReviewComments?
  var body: some View {
    LazyVStack(alignment: .leading, spacing: 0) {
      ForEach(rows, id: \.self) { i in
        let source = lines[i]
        DiffRow(line: sign + source, wrap: wrap, comments: comments,
          target: comments == nil ? nil : lines.reviewTarget(at: i, source: source)?.inTurn(turn))
      }
    }.textSelection(.enabled)
  }
}

struct DiffText: View {
  let value: String
  var wrap = false
  var heightLimit: CGFloat?
  var review: DiffReviewInput?
  @State private var indexed: DiffLines?
  @State private var measured: CGFloat?

  var body: some View {
    let request = DiffRequest(text: value, review: review)
    ScrollView(wrap ? .vertical : [.horizontal, .vertical]) {
      if let lines = indexed, request.matches(lines) {
        DiffRows(lines: lines, rows: lines.indices, wrap: wrap)
          .onGeometryChange(for: CGFloat?.self) { proxy in
            heightLimit.map { min($0, ceil(proxy.size.height)) }
          } action: { measured = $0 }
      } else if !value.isEmpty {
        ProgressView().controlSize(.small)
      }
    }.frame(height: measured ?? heightLimit)
      .frame(maxWidth: .infinity, maxHeight: heightLimit == nil ? .infinity : nil, alignment: .topLeading)
      .task(id: request) {
        guard !Task.isCancelled else { return }
        if let indexed, request.matches(indexed) { return }
        guard let lines = try? await readProject({ try DiffLines(request.text, review: request.review) }),
          !Task.isCancelled else {
          return
        }
        indexed = lines
      }
  }
}
#if !LEGACY_TURN_PLAN
private struct LivePlanCard: View {
  let plan: TurnPlan
  @State private var expanded = true

  @ViewBuilder private func marker(_ status: TurnPlan.Status) -> some View {
    switch status {
    case .completed: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
    case .inProgress: Image(systemName: "circle.dotted").foregroundStyle(Color.accentColor)
    case .pending: Image(systemName: "circle").foregroundStyle(.secondary)
    }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Button {
          expanded.toggle()
        } label: {
          HStack {
            Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption)
            Text("本轮计划").font(.callout.bold())
            Text("\(plan.completed) / \(plan.steps.count)").monospacedDigit().foregroundStyle(.secondary)
            Spacer()
          }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityValue(expanded ? "已展开" : "已收起")
        ClipboardButton(title: "复制计划") { MessageClipboard.copy(plan.copyText, to: .general) }
          .labelStyle(.iconOnly).controlSize(.small)
      }
      if expanded {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 7) {
            if !plan.explanation.isEmpty {
              Text(verbatim: plan.explanation).font(.callout).foregroundStyle(.secondary)
            }
            ForEach(plan.steps.indices, id: \.self) { index in
              let step = plan.steps[index]
              HStack(alignment: .firstTextBaseline, spacing: 7) {
                marker(step.status).accessibilityLabel(step.status.title)
                Text(verbatim: step.text).fontWeight(step.status == .inProgress ? .medium : .regular)
                  .fixedSize(horizontal: false, vertical: true)
              }.accessibilityElement(children: .combine)
            }
          }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }.hoverScroll().frame(maxHeight: 190)
      } else if let current = plan.steps.first(where: { $0.status == .inProgress }) {
        Text(verbatim: current.text).lineLimit(2).font(.callout).foregroundStyle(.secondary)
      }
    }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
      .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 11))
  }
}
#endif

#if !LEGACY_COLLABORATION && !LEGACY_CORE && !LEGACY_RUNTIME
struct AgentTreeCard: View {
  let tree: AgentTree
  @State private var expanded = false

  private func marker(_ status: AgentTree.Status) -> (String, Color) {
    switch status {
    case .completed: ("checkmark.circle.fill", .green)
    case .running: ("circle.dotted", .accentColor)
    case .waiting, .starting: ("clock", .secondary)
    case .failed, .missing: ("exclamationmark.circle", .red)
    case .interrupted: ("pause.circle", .orange)
    case .closed: ("stop.circle", .secondary)
    case .unknown: ("questionmark.circle", .secondary)
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Button {
        expanded.toggle()
      } label: {
        HStack(spacing: 7) {
          Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption)
          Text("子代理").font(.callout.bold())
          Text("已完成 \(tree.completed)/\(tree.nodes.count)").monospacedDigit()
          if tree.failures > 0 {
            Text("\(tree.failures) 异常").font(.caption).foregroundStyle(.secondary)
          }
          Spacer(minLength: 0)
          Text("本轮快照").font(.caption).foregroundStyle(.secondary)
        }.lineLimit(1).contentShape(Rectangle())
      }.accessibilityIdentifier("activity.agents.toggle")
        .accessibilityValue(expanded ? "已展开" : "已收起")
        .help("按本轮事件汇总最近一次已知状态。展开工具记录可查看原始消息。")
      if expanded {
        ScrollView {
          LazyVStack(spacing: 0) {
            ForEach(tree.nodes) { node in
              let (symbol, color) = marker(node.status)
              HStack(spacing: 7) {
                if node.depth > 0 {
                  Image(systemName: "arrow.turn.down.right").foregroundStyle(.tertiary).font(.caption2)
                }
                Text(verbatim: node.name).truncationMode(.middle)
                Spacer(minLength: 0)
                if let ms = node.durationMs {
                  Text(ms < 1000 ? "\(ms) ms" : String(format: "%.1f s", Double(ms) / 1000))
                    .monospacedDigit().font(.caption).foregroundStyle(.secondary)
                }
                Image(systemName: symbol).foregroundStyle(color).frame(width: 14)
                Text(verbatim: node.status.rawValue).foregroundStyle(.secondary)
              }.lineLimit(1).padding(.leading, CGFloat(min(5, node.depth)) * 12)
                .frame(height: 24).help(node.path.isEmpty ? node.id : node.path + "\n" + node.id)
                .accessibilityElement(children: .combine).accessibilityLabel(node.name)
                .accessibilityValue(node.status.rawValue)
            }
          }.font(.callout).padding(.trailing, 4)
        }.hoverScroll().frame(maxHeight: CGFloat(min(tree.nodes.count, 8)) * 24)
      }
    }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
      .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 11))
  }
}
#endif

// Subscribe only while Activity is visible. Read the records here so a stdout
// batch refreshes previews, filters and expanded output without resetting them.
private struct LiveActivityFeed: View {
  @ObservedObject var chat: Chat
  #if !LEGACY_COMMAND_OUTPUT
    @ObservedObject private var output: TranscriptRevision
    init(chat: Chat) {
      self.chat = chat
      self.output = chat.commandOutput
    }
  #endif
  var body: some View {
    let records = chat.lines.filter { $0.kind == .tool }
    #if !LEGACY_COLLABORATION && !LEGACY_CORE && !LEGACY_RUNTIME
      if let tree = AgentTree.current(chat, records: records) {
        AgentTreeCard(tree: tree).buttonStyle(.plain).id(tree.turn).id(chat.sessionID).id(chat.id)
      }
    #endif
    #if LEGACY_TURN_PLAN
      ActivityFeed(records: records, running: chat.running)
    #else
      if let plan = chat.turnPlan {
        LivePlanCard(plan: plan).id(plan.turn)
      }
      if chat.turnPlan == nil || !records.isEmpty {
        ActivityFeed(records: records, running: chat.running)
      }
    #endif
  }
}

private struct FilteredActivities<Content: View>: View {
  let records: [Line]
  let placeholder: String
  @ViewBuilder let content: ([Line]) -> Content
  @State private var filter = ""
  @State private var search = ActivityFilter()
  var body: some View {
    let request = ActivityFilter.Request(query: filter, records: records)
    let generation = search.generation
    let visible = request.visible(search.matches)
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        TextField(placeholder, text: $filter).textFieldStyle(.roundedBorder)
          .onExitCommand { filter = "" }
        if !filter.isEmpty {
          Button("清空筛选", systemImage: "xmark.circle.fill") { filter = "" }
            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary).help("清空筛选  Esc")
        }
      }
      if visible.isEmpty && !filter.isEmpty && search.matches?.request.query != filter {
        ProgressView().controlSize(.small).accessibilityLabel("正在筛选")
      } else if visible.isEmpty {
        ContentUnavailableView(filter.isEmpty ? "暂无工具调用" : "未找到匹配项",
          systemImage: filter.isEmpty ? "terminal" : "magnifyingglass")
      } else {
        content(visible)
      }
    }
    .onChange(of: request, initial: true) { _, value in search.submit(value) }
    .task(id: generation) {
      while generation == search.generation, search.pending != nil {
        do {
          try await Task.sleep(for: .milliseconds(90))
          guard generation == search.generation, let next = search.pending else { return }
          let result = try await readProject { [previous = search.matches] in
            try next.scan(after: previous)
          }
          search.receive(result, generation: generation)
        } catch { return }
      }
    }
  }
}

struct ActivityFeed: View {
  let records: [Line]
  let running: Bool
  @State private var expanded = Set<String>()
  var body: some View {
    FilteredActivities(records: records, placeholder: "筛选命令和输出") { visible in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 10) {
          ForEach(visible) { row in
            let open = expanded.contains(row.id)
            VStack(alignment: .leading, spacing: 6) {
              Button {
                if open { expanded.remove(row.id) } else { expanded.insert(row.id) }
              } label: {
                HStack {
                  Image(systemName: row.activityIcon)
                  Text(row.activityTitle).lineLimit(2).font(.callout.bold())
                  ActivityStatus(activity: row.activity, running: running).font(.caption)
                    .foregroundStyle(.secondary)
                  Spacer()
                  Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption)
                }.contentShape(Rectangle())
              }.buttonStyle(.plain)
              if open {
                if row.label.hasPrefix("文件变更") {
                  DiffText(value: row.text).frame(height: 260)
                } else {
                  ScrollView {
                    Text(row.text.isEmpty ? "暂无输出" : row.text).font(
                      .system(size: 12, design: .monospaced)
                    ).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                  }.frame(maxHeight: 280)
                }
                ClipboardButton(title: "复制内容") { MessageClipboard.copy(row.text, to: .general) }
                  .controlSize(.small).disabled(row.text.isEmpty)
              } else if !row.text.isEmpty {
                Text(String(row.text.prefix(240))).font(.system(size: 12, design: .monospaced))
                  .lineLimit(2).foregroundStyle(.secondary)
              }
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading).background(
              .primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 11))
          }
        }
      }
    }
  }
}

struct FileBrowser: View {
  let root: URL
  let revision: Int
  var chat: Chat? = nil
  @State private var quickLook: ReplyLink.Preview?
  @State private var folder: URL?
  @State private var selected: URL?
  @State private var search = ""
  @State private var preview: BrowserPreview?
  private var dir: URL { folder ?? root }
  private var request: BrowserRequest {
    BrowserRequest(root: root, directory: dir, file: selected, revision: revision)
  }
  // Resolve only on activation, never while rendering a directory listing.
  private func open(_ file: URL, for key: BrowserRequest) {
    guard request == key, preview?.request == key else { return }
    guard ProjectReader.canBrowse(file, root: root) else {
      quickLook = .unavailable
      return
    }
    switch ReplyLink(file, project: root.path) {
    case .document(let document): quickLook = .document(document)
    case .image(let url): quickLook = .image(url)
    case .reveal: selected = file
    default: quickLook = .unavailable
    }
  }

  @ViewBuilder private func actions(_ url: URL) -> some View {
    Button("在访达中显示", systemImage: "folder") {
      guard preview?.request == request else { return }
      guard ProjectReader.canBrowse(url, root: root) else { preview?.error = "项目内容已变化，请刷新"; return }
      NSWorkspace.shared.activateFileViewerSelecting([url])
    }
    Button("复制路径", systemImage: "doc.on.doc") {
      guard preview?.request == request else { return }
      guard ProjectReader.canBrowse(url, root: root) else { preview?.error = "项目内容已变化，请刷新"; return }
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(url.path, forType: .string)
    }
  }
  var body: some View {
    let key = request
    let target = key.target
    let current = preview?.matching(key)
    let loading = current == nil
    let error = current?.error ?? ""
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        if selected != nil || dir.path != root.path {
          Button {
            if selected != nil {
              selected = nil
            } else {
              folder = dir.deletingLastPathComponent()
              search = ""
            }
          } label: {
            Image(systemName: "chevron.left")
          }.buttonStyle(.plain).help("返回上一级").accessibilityLabel("返回上一级")
        }
        Text(target.lastPathComponent).lineLimit(1).truncationMode(.middle).font(
          .headline
        ).help(target.path)
        Spacer()
        if loading { ProgressView().controlSize(.small) }
        Menu { actions(target) } label: { Image(systemName: "ellipsis.circle") }
          .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(loading)
          .help("在访达中显示或复制路径").accessibilityLabel("文件与目录操作")
      }
      if !error.isEmpty { Text(error).foregroundStyle(.secondary) }
      if key.file != nil {
        if let content = current?.content {
          ScrollView([.vertical, .horizontal]) {
            Text(content).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
              .fixedSize()
          }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).id(key)
        }
      } else {
        let query = search
        let visible = current?.visible(query)
        HStack(spacing: 6) {
          TextField("查找当前目录", text: $search).textFieldStyle(.roundedBorder)
            .onExitCommand { search = "" }
          if visible == nil && !loading && error.isEmpty {
            ProgressView().controlSize(.small).accessibilityLabel("正在筛选当前目录")
          }
          if !search.isEmpty {
            Button("清空筛选", systemImage: "xmark.circle.fill") { search = "" }
              .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary).help("清空筛选  Esc")
          }
        }
        ScrollView {
          LazyVStack(spacing: 2) {
            ForEach(visible ?? []) { entry in
              Button {
                guard request == key else { return }
                if entry.directory {
                  folder = entry.url
                  search = ""
                } else {
                  open(entry.url, for: key)
                }
              } label: {
                HStack {
                  Image(systemName: entry.directory ? "folder.fill" : "doc").foregroundStyle(
                    entry.directory ? Color.accentColor : Color.secondary
                  ).frame(width: 18)
                  Text(entry.name).lineLimit(1).truncationMode(.middle)
                  Spacer()
                  if entry.directory {
                    Image(systemName: "chevron.right").foregroundStyle(.secondary).font(.caption2)
                  }
                }.padding(.vertical, 6).contentShape(Rectangle())
              }.buttonStyle(.plain).help(entry.url.path)
                .onKeyPress(.space) {
                  guard !entry.directory else { return .ignored }
                  open(entry.url, for: key)
                  return .handled
                }
                .contextMenu { actions(entry.url) }.accessibilityActions { actions(entry.url) }
            }
            if visible?.isEmpty == true && error.isEmpty {
              Text(search.isEmpty ? "没有可见文件" : "未找到匹配项").foregroundStyle(.secondary)
            }
          }
        }.task(id: query) {
          guard let current, visible == nil, error.isEmpty else { return }
          do {
            let matches = try await readProject { try current.matches(query) }
            guard preview?.id == current.id, request == key, query == search else { return }
            preview?.filtered = (query, matches)
          } catch { return }
        }.id(current?.id)
      }
      Spacer(minLength: 0)
    }.filePreview($quickLook, chat: chat)
    .task(id: key) {
      guard !Task.isCancelled, request == key else { return }
      let previous = preview?.request.directory == key.directory ? preview?.entries ?? [] : []
      let result: BrowserPreview
      do {
        result = try await readProject {
          guard ProjectReader.canBrowse(target, root: key.root) else {
            return BrowserPreview(request: key, error: "项目内容已变化或超出项目范围，请刷新")
          }
          if key.file == nil {
            return BrowserPreview(request: key, entries: try ProjectReader.entries(target, previous: previous))
          }
          return BrowserPreview(request: key, content: try ProjectReader.text(target))
        }
      } catch { result = BrowserPreview(request: key, error: error.localizedDescription) }
      guard !Task.isCancelled, request == key else { return }
      preview = result
    }
  }
}
private struct TurnCounts: View {
  let added: Int
  let removed: Int
  var showZero = false
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    if showZero || added + removed > 0 {
      HStack(spacing: 7) {
        Text("+\(added)").foregroundStyle(scheme == .dark ? .green : Color(red: 0.09, green: 0.47, blue: 0.24))
        Text("−\(removed)").foregroundStyle(scheme == .dark ? .red : Color(red: 0.77, green: 0.19, blue: 0.16))
      }.monospacedDigit().fixedSize()
    }
  }
}

private struct ReviewEditor: View {
  let comments: ReviewComments
  @Bindable var edit: ReviewComments.Edit
  @FocusState private var focused: Bool

  var body: some View {
    let target = edit.target
    VStack(alignment: .leading, spacing: 6) {
      Text(verbatim: target.location).font(.callout.weight(.medium))
        .lineLimit(1).truncationMode(.middle).help(target.location)
      Text(verbatim: target.excerpt).font(.system(.caption, design: .monospaced))
        .foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
      TextField("写下批注", text: $edit.text, axis: .vertical)
        .lineLimit(2...5).textFieldStyle(.roundedBorder)
        .accessibilityIdentifier("review.opinion").focused($focused)
        .onAppear { focused = true }
        .onExitCommand { focused = false }
      HStack {
        if comments[target] != nil {
          Button("删除批注", role: .destructive) { if comments.edit === edit { comments.remove() } }
            .accessibilityIdentifier("review.delete")
        }
        Spacer()
        Button("取消") { if comments.edit === edit { comments.cancel() } }
          .accessibilityIdentifier("review.cancel")
        Button("保存批注") { if comments.edit === edit { comments.save(edit.text) } }.buttonStyle(.borderedProminent)
          .accessibilityIdentifier("review.save")
          .keyboardShortcut(focused ? KeyboardShortcut(.return, modifiers: .command) : nil)
          .disabled(edit.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      }.controlSize(.small)
    }
  }
}

// Keep the editor outside the lazy rows. It stays mounted while scrolling,
// switching files, or refreshing a live patch, even on a narrow inspector.
struct ReviewControls: View {
  let chat: Chat
  let comments: ReviewComments
  var added: () -> Void = {}
  @State private var failed = false

  var body: some View {
    if let edit = comments.edit {
      Divider()
      ReviewEditor(comments: comments, edit: edit).id(ObjectIdentifier(edit))
    } else if !comments.notes.isEmpty {
      Divider()
      HStack {
        Menu {
          ForEach(comments.notes) { note in
            Button { comments.begin(note.id) } label: {
              Text(verbatim: note.id.location + " · " + note.text.prefix(40))
            }
          }
          Divider()
          Button("放弃全部批注", role: .destructive) { comments.discard(); failed = false }
        } label: {
          Label("\(comments.notes.count) 条批注", systemImage: "text.bubble")
        }.fixedSize().accessibilityIdentifier("review.notes").help("查看、编辑或删除批注")
        Spacer()
        Button("加入草稿") {
          if comments.addToDraft(in: chat) { failed = false; added() }
          else { failed = true }
        }.buttonStyle(.borderedProminent).accessibilityIdentifier("review.insert")
          .help("将全部批注追加到原草稿，确认后再发送")
      }.controlSize(.small)
      if failed {
        Text("请回到原会话再加入草稿。").font(.caption).foregroundStyle(.secondary)
      }
    }
  }
}

private struct ReviewPane<Content: View>: View {
  @ObservedObject var chat: Chat
  let added: (() -> Void)?
  let content: Content
  @State private var token = UUID()

  init(chat: Chat, added: (() -> Void)? = nil, @ViewBuilder content: () -> Content) {
    self.chat = chat
    self.added = added
    self.content = content()
  }

  var body: some View {
    let comments = ReviewComments.forChat(chat)
    VStack(alignment: .leading, spacing: 10) {
      content.environment(comments)
      // Only the foremost surface should mount the field and its shortcut.
      if added != nil || comments.sheet == nil {
        ReviewControls(chat: chat, comments: comments, added: added ?? {})
      }
    }
    .interactiveDismissDisabled(added != nil && comments.hasWork)
    .onAppear { if added != nil { comments.sheet = token } }
    .onDisappear { if comments.sheet == token { comments.sheet = nil } }
    .id(ObjectIdentifier(comments))
  }
}

// Loading and empty live replacements must have the same dismissal rules
// as a rendered patch. Explicit closing keeps pending work in the inspector.
private struct CloseReview: View {
  var title = "完成"
  @Environment(\.dismiss) private var dismiss
  @Environment(ReviewComments.self) private var comments
  var body: some View {
    Button(comments.hasWork ? "保留批注并关闭" : title) { dismiss() }
      .keyboardShortcut(comments.hasWork ? nil : .cancelAction)
      .help(comments.hasWork ? "可在差异面板继续编辑" : title)
  }
}

private struct TurnDiffPreview: View {
  let index: ReplyChanges.Index
  let turn: Data
  @State private var selection = -1
  @State private var history: ReplyChanges.Index.History?
  @State private var failedSelection: Int?

  private var note: String {
    if index.patch != nil { return "仅显示 Codex 跟踪的本轮汇总补丁，可能不含命令产生的改动。" }
    #if LEGACY_FILE_EDITS || LEGACY_ACTIVITY
      return "按次累计已完成的编辑。选择文件时会显示涉及它的整次记录，可能包含其他文件。"
    #else
      return "按编辑顺序显示，增删行数按次累计。可能不含命令产生的改动。"
    #endif
  }

  private func record(_ block: ReplyChanges.Index.Block, number: Int) -> some View {
    let sign = block.kind == "add" ? "+" : block.kind == "delete" ? "-" : ""
    let action = sign == "+" ? "新增" : sign == "-" ? "删除" : "修改"
    let rows = block.lines.indices.dropLast(block.lines.source.utf8.last == 10 ? 1 : 0)
    return VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 7) {
        Text("\(number) · \(action)").monospacedDigit().foregroundStyle(.secondary)
        Text(verbatim: block.title).fontWeight(.medium)
      }.font(.callout).padding(.horizontal, 6).textSelection(.enabled)
      if block.lines.source.isEmpty {
        Text("空文件").font(.callout).foregroundStyle(.secondary).padding(.horizontal, 6)
      } else {
        DiffRows(lines: block.lines, rows: rows, sign: sign, turn: turn)
      }
    }
  }

  var body: some View {
    let current = history?.selection == selection ? history : nil
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(index.patch == nil ? "本轮编辑记录" : "Codex 本轮差异").font(.headline)
        TurnCounts(added: index.added, removed: index.removed).font(.callout)
        Spacer()
        ClipboardButton(title: index.patch == nil ? "复制记录" : "复制差异") {
          MessageClipboard.copy(index.patch?.text(for: selection) ?? current?.copyText ?? "", to: .general)
        }.disabled(index.patch == nil && current == nil).id(selection)
        CloseReview()
      }
      Text(note).font(.callout).foregroundStyle(.secondary)
      if index.files.count > 1 {
        ScrollView {
          LazyVStack(spacing: 0) {
            ForEach(-1..<index.files.count, id: \.self) { i in
              let file = i >= 0 ? index.files[i] : nil
              let title = file?.path ?? "全部文件（\(index.files.count)）"
              Button {
                selection = i
              } label: {
                HStack(spacing: 7) {
                  Image(systemName: file == nil ? "doc.on.doc" : "doc").frame(width: 16)
                  Text(verbatim: title).lineLimit(1).truncationMode(.middle)
                  Spacer()
                  TurnCounts(added: file?.added ?? index.added, removed: file?.removed ?? index.removed)
                }.padding(.horizontal, 8).frame(height: 26)
                  .background(selection == i ? Color.accentColor.opacity(0.12) : .clear,
                    in: RoundedRectangle(cornerRadius: 6))
                  .contentShape(Rectangle())
              }.buttonStyle(.plain).help(title)
                .accessibilityAddTraits(selection == i ? .isSelected : [])
            }
          }
        }.font(.callout).frame(height: CGFloat(min(index.files.count + 1, 5)) * 26)
      }
      Divider()
      ScrollView([.horizontal, .vertical]) {
        if let patch = index.patch {
          DiffRows(lines: patch.lines, rows: patch.rows(for: selection), turn: turn)
        } else if let current {
          LazyVStack(alignment: .leading, spacing: 18) {
            ForEach(current.blocks.indices, id: \.self) { i in
              record(current.blocks[i], number: i + 1)
            }
          }
        } else if failedSelection == selection {
          Text("无法读取编辑记录").foregroundStyle(.secondary)
        } else {
          ProgressView().controlSize(.small).accessibilityLabel("正在读取编辑记录")
        }
      }.id(selection).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
      .task(id: selection) { [selection] in
        guard index.patch == nil, current == nil else { return }
        failedSelection = nil
        let records = try? await readProject { try index.history(for: selection) }
        guard !Task.isCancelled else { return }
        if records == nil { failedSelection = selection }
        history = records
      }
  }
}

private struct TurnDiffSheet: ViewModifier {
  let chat: Chat
  @Binding var showing: Bool
  let index: ReplyChanges.Index?
  let failed: Bool
  let turn: String
  var empty = false
  @State private var added = false

  func body(content: Content) -> some View {
    content.sheet(isPresented: $showing, onDismiss: {
      guard added else { return }
      added = false
      if chat.acceptsComposerInput { chat.workspace?.focusComposer() }
    }) {
      ReviewPane(chat: chat, added: { added = true; showing = false }) {
        if let index {
          TurnDiffPreview(index: index, turn: Data(turn.utf8)).id(index.patch?.id ?? index.id)
        } else {
          DiffLoading(failed: failed, empty: empty)
        }
      }.padding(18).frame(minWidth: 560, idealWidth: 760, minHeight: 340, idealHeight: 520)
    }
  }
}

private struct DiffLoading: View {
  let failed: Bool
  let empty: Bool

  var body: some View {
    VStack(spacing: 16) {
      if empty {
        Text("本轮暂无差异").foregroundStyle(.secondary)
      } else if failed {
        Label("无法读取本轮差异", systemImage: "exclamationmark.triangle")
      } else {
        ProgressView().accessibilityLabel("正在读取本轮差异")
      }
      CloseReview(title: failed || empty ? "完成" : "取消")
    }.frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

struct ReplyChangesButton: View {
  let changes: ReplyChanges
  let chat: Chat
  @State private var loaded: (source: ReplyChanges, index: ReplyChanges.Index?)?
  @State private var showing = false
  @State private var hovered = false

  var body: some View {
    let current = loaded?.source == changes
    let index = current ? loaded?.index : nil
    let hint = changes.patch == nil ? "查看本轮编辑记录，按次累计" : "查看本轮汇总补丁"
    Button { showing = true } label: {
      HStack(spacing: 7) {
        if let index {
          let title = Text("\(index.files.count) 个文件").fontWeight(.medium)
          ViewThatFits(in: .horizontal) {
            HStack(spacing: 7) {
              Image(systemName: "doc.text").foregroundStyle(.secondary)
              title
            }.fixedSize()
            title.minimumScaleFactor(0.8)
          }
          TurnCounts(added: index.added, removed: index.removed, showZero: true)
        } else {
          Text("查看本轮改动")
        }
        Image(systemName: "chevron.right").font(.caption2.weight(.medium)).foregroundStyle(.secondary)
      }.font(.callout).lineLimit(1).padding(.horizontal, 9).frame(height: 28)
        .background(.primary.opacity(hovered ? 0.09 : 0.045), in: RoundedRectangle(cornerRadius: 7))
        .contentShape(Rectangle())
    }.buttonStyle(.plain).help(hint)
      .accessibilityHint(hint)
      .onHover { hovered = $0 }
      .modifier(TurnDiffSheet(chat: chat, showing: $showing, index: index, failed: current, turn: changes.turn))
      .task(id: changes) {
        guard !current else { return }
        let result = try? await readProject { try changes.index() }
        guard !Task.isCancelled else { return }
        loaded = (changes, result)
      }
      .onChange(of: Data(changes.turn.utf8)) { showing = false }
      .onDisappear { showing = false }
  }
}

#if !LEGACY_TURN_DIFF
struct TurnDiffButton: View {
  @ObservedObject var patch: TurnDiff
  let chat: Chat
  @State private var showing = false
  @State private var loaded: (source: DiffRequest, index: TurnPatch?)?

  private var turn: String {
    #if LEGACY_CORE
      chat.activeTurn
    #else
      chat.activeTurn.isEmpty ? chat.lastTurnID : chat.activeTurn
    #endif
  }

  var body: some View {
    if !patch.text.isEmpty || showing {
      let request = DiffRequest(text: showing ? patch.text : "")
      let current = loaded?.source == request
      Button {
        showing = true
      } label: {
        HStack {
          Label("查看本轮差异", systemImage: "doc.text.magnifyingglass")
          Spacer()
          Image(systemName: "arrow.up.left.and.arrow.down.right").font(.caption)
        }.foregroundStyle(.tint).contentShape(Rectangle())
      }.buttonStyle(.plain)
        .help("查看 Codex 本轮跟踪的补丁")
        .modifier(TurnDiffSheet(chat: chat, showing: $showing,
          index: current ? loaded?.index.map { ReplyChanges.Index($0) } : nil, failed: current,
          turn: turn, empty: patch.text.isEmpty))
        .task(id: request) {
          guard !request.text.isEmpty else { loaded = nil; return }
          let result = try? await readProject { try TurnPatch(request.text) }
          guard !Task.isCancelled else { return }
          loaded = (request, result)
        }
        .onDisappear { showing = false }
    }
  }
}
#endif

private struct GitPatch: View {
  let directory: URL
  let project: URL
  let change: Change
  let back: () -> Void
  @State private var text: String?
  @State private var failure: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Button(action: back) {
          Label(change.displayPath, systemImage: "chevron.left").lineLimit(2).truncationMode(.middle)
        }.buttonStyle(.plain).help("返回变更列表\n" + change.displayPath)
        Spacer()
        if let text, !text.isEmpty {
          ClipboardButton(title: "复制所示差异") { MessageClipboard.copy(text, to: .general) }
            .labelStyle(.iconOnly).buttonStyle(.plain)
        }
      }
      if let failure { Text(failure).foregroundStyle(.secondary).textSelection(.enabled) }
      else if let text {
        DiffText(value: text, review: .git(change, directory: directory == project ? nil : directory.path))
      } else { ProgressView().controlSize(.small).accessibilityLabel("正在读取差异") }
    }.task {
      do {
        let value = try await readProject { [directory, change] in try ProjectReader.patch(directory, change) }
        if !Task.isCancelled { text = value }
      } catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }
  }
}

private struct GitChangeList: View {
  let changes: [Change]
  @Binding var filter: GitChangeFilter
  let returningTo: Change.ID?
  let select: (Change) -> Void
  @State private var filtered: (filter: GitChangeFilter, items: [Change])?

  private var visible: [Change]? {
    if !filter.active { return changes }
    return filtered?.filter == filter ? filtered?.items : nil
  }
  @ViewBuilder private func actions(_ change: Change) -> some View {
    Button("复制相对路径", systemImage: "doc.on.doc") {
      _ = MessageClipboard.copy(change.path, to: .general)
    }.disabled(!change.readable)
    if let source = change.originalPath {
      Button("复制原路径", systemImage: "doc.on.doc") {
        _ = MessageClipboard.copy(source, to: .general)
      }.disabled(!change.readable)
    }
  }
  var body: some View {
    let request = filter
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        TextField("筛选变更路径", text: $filter.query).textFieldStyle(.roundedBorder)
          .onExitCommand { filter.query = "" }
        Picker("变更类型", selection: $filter.scope) {
          ForEach(GitChangeFilter.Scope.allCases, id: \.self) { scope in
            Text(scope.rawValue).tag(scope)
          }
        }.labelsHidden().pickerStyle(.menu).fixedSize()
      }
      HStack {
        if let visible {
          Text(filter.active ? "匹配 \(visible.count) 项，共 \(changes.count) 项" : "工作区改动 · \(changes.count) 项")
            .foregroundStyle(.secondary).monospacedDigit()
        } else { Text("筛选中…").foregroundStyle(.secondary) }
        Spacer()
        if filter.active {
          Button("清除筛选") { filter = GitChangeFilter() }.buttonStyle(.link)
        }
      }.font(.caption)
      if let visible {
        if visible.isEmpty {
          Text("没有匹配的改动").foregroundStyle(.secondary)
        } else {
          ScrollViewReader { proxy in
            ScrollView {
              LazyVStack(spacing: 4) {
                ForEach(visible) { change in
                  Button { select(change) } label: {
                    HStack {
                      Text(verbatim: change.status).font(.system(.caption, design: .monospaced).bold())
                        .foregroundStyle(change.status.contains("D") ? Color.red : Color.accentColor)
                      Text(verbatim: change.displayPath).lineLimit(2).truncationMode(.middle)
                      Spacer()
                      Image(systemName: "chevron.right").font(.caption)
                    }.padding(.vertical, 5).contentShape(Rectangle())
                  }.buttonStyle(.plain).help(change.displayPath)
                    .contextMenu { actions(change) }.accessibilityActions { actions(change) }
                }
              }
            }.onAppear {
              if let returningTo { proxy.scrollTo(returningTo, anchor: .center) }
            }
          }
        }
      }
    }.task(id: request) {
      guard request.active else { return }
      do {
        if !request.query.isEmpty { try await Task.sleep(for: .milliseconds(90)) }
        let rows = try await readProject { [changes] in try request.matches(changes) }
        if request == filter { filtered = (request, rows) }
      } catch { return } // Typing or switching repositories cancels pending work.
    }
  }
}

private struct EditHistory: View {
  @ObservedObject var chat: Chat
  private struct FilterRequest: Equatable {
    let history: UUID?
    let query: String
  }

  @State private var indexed: (revision: Int, value: FileChangeHistory)?
  @State private var search: (request: FilterRequest, turns: [FileChangeHistory.Turn])?
  @State private var filter = ""
  @State private var expanded: FileChangeHistory.Event.ID?
  @State private var wrap = true

  private var revision: Int {
    #if LEGACY_EARLIER_OUTPUT
      chat.revision
    #else
      // Reply and command output can advance the transcript without changing any edit record.
      chat.earlierOutput.base
    #endif
  }

  private func isCurrent(_ source: Int) -> Bool {
    if source == revision { return true }
    #if LEGACY_EARLIER_OUTPUT && !LEGACY_STREAM && !LEGACY_CORE
      // Older hosts can still prove that only the last reply has been appended to.
      if let last = chat.lines.last, last.kind == .agent {
        return chat.textAppends.accepts(last.id, since: source)
      }
    #endif
    return false
  }

  private func heading(_ turn: FileChangeHistory.Turn) -> some View {
    let fallback = turn.id.isEmpty ? "轮次未知" : "轮次 " + String(turn.id.suffix(8))
    return VStack(alignment: .leading, spacing: 3) {
      Text(verbatim: turn.prompt.isEmpty ? fallback : turn.prompt)
        .fontWeight(.semibold).lineLimit(2)
      if let date = completionTime(turn.id) {
        Text(date, format: .dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
          .font(.caption).monospacedDigit().foregroundStyle(.secondary)
          .help(date.formatted(date: .long, time: .standard))
      } else if !turn.prompt.isEmpty {
        Text(verbatim: fallback).font(.caption).foregroundStyle(.secondary)
      }
    }.frame(maxWidth: .infinity, alignment: .leading).help(turn.id)
  }

  private func completionTime(_ turn: String) -> Date? {
    #if LEGACY_REPLY_TIME
      nil
    #else
      chat.completionTimes[turn]
    #endif
  }

  private func event(_ event: FileChangeHistory.Event, revision source: Int) -> some View {
    let row = event.row
    let open = expanded == event.id
    let paths = row.activity?.paths ?? []
    let name = paths.first.map(displayDiffPath) ?? "文件变更"
    let title = name + (paths.count > 1 ? " 等 \(paths.count) 项" : "")
    let live = chat.running && !chat.activeTurn.isEmpty && row.activityTurn == chat.activeTurn[...]
    return VStack(alignment: .leading, spacing: 6) {
      Button {
        expanded = open ? nil : event.id
      } label: {
        HStack(spacing: 7) {
          Image(systemName: paths.count > 1 ? "doc.on.doc" : "doc").foregroundStyle(.secondary)
          Text(verbatim: title).lineLimit(2).truncationMode(.middle).layoutPriority(1)
          Spacer(minLength: 0)
          if let activity = row.activity, activity.state == .done {
            TurnCounts(added: activity.additions, removed: activity.deletions)
          } else if row.activity?.state == .unspecified {
            Text("结果未确认").foregroundStyle(.secondary).fixedSize()
          } else {
            ActivityStatus(activity: row.activity, running: live).foregroundStyle(.secondary).fixedSize()
          }
          Image(systemName: open ? "chevron.down" : "chevron.right")
            .font(.caption).foregroundStyle(.secondary)
        }.contentShape(Rectangle())
      }.buttonStyle(.plain).help(paths.prefix(8).map(displayDiffPath).joined(separator: "\n"))
        .accessibilityValue(open ? "已展开" : "已收起")
      if open {
        if row.text.isEmpty {
          Text("记录中没有差异正文。").foregroundStyle(.secondary)
        } else {
          HStack {
            Toggle("自动换行", isOn: $wrap)
            Spacer()
            ClipboardButton(title: "复制记录") {
              isCurrent(source) && MessageClipboard.copy(row.text, to: .general)
            }.labelStyle(.iconOnly)
          }.controlSize(.small)
          DiffText(value: row.text, wrap: wrap, heightLimit: 240, review: .history(row, id: event.id))
        }
      }
    }.font(.callout).padding(8).background(
      .primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
  }

  var body: some View {
    let source = indexed.flatMap { isCurrent($0.revision) ? $0.revision : nil } ?? revision
    let current = indexed?.revision == source ? indexed?.value : nil
    let request = FilterRequest(history: current?.id, query: filter)
    let turns = filter.isEmpty ? current?.turns : search.flatMap {
      $0.request == request ? $0.turns : nil
    }
    let previous = filter.isEmpty ? indexed?.value.turns : search?.turns
    VStack(alignment: .leading, spacing: 10) {
      Text("文件变更按次统计，可能不含命令产生的改动。")
        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      if current?.turns.isEmpty != true {
        HStack(spacing: 6) {
          TextField("筛选路径和变更内容", text: $filter).textFieldStyle(.roundedBorder)
            .onExitCommand { filter = "" }
          if !filter.isEmpty {
            Button("清空筛选", systemImage: "xmark.circle.fill") { filter = "" }
              .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary).help("清空筛选  Esc")
          }
        }
      }
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 6) {
          ForEach(turns ?? previous ?? []) { turn in
            Section {
              ForEach(turn.events) { event($0, revision: source) }
            } header: {
              heading(turn).padding(.top, 6)
            }
          }
        }
      }
      // Keep the scroll layout while refreshing. Old rows cannot receive
      // clicks or appear to belong to a newer transcript or query.
      .opacity(turns == nil ? 0 : 1)
      .disabled(turns == nil).accessibilityHidden(turns == nil)
      .overlay {
        if current?.turns.isEmpty == true {
          ContentUnavailableView("暂无文件变更记录", systemImage: "clock.arrow.circlepath",
            description: Text("已载入的消息中没有可回看的文件变更事件。"))
        } else if let turns, turns.isEmpty {
          ContentUnavailableView("未找到匹配项", systemImage: "magnifyingglass")
        } else if turns == nil {
          ProgressView().controlSize(.small).accessibilityLabel(current == nil ? "正在读取文件变更" : "正在筛选")
        }
      }
    }
    .task(id: source) {
      guard isCurrent(source), indexed?.revision != source else { return }
      let lines = chat.lines
      guard let history = try? await readProject({ try FileChangeHistory(lines) }),
        !Task.isCancelled, isCurrent(source) else { return }
      indexed = (source, history)
    }
    .task(id: request) {
      guard !request.query.isEmpty else { search = nil; return }
      guard let current, search?.request != request else { return }
      do {
        try await Task.sleep(for: .milliseconds(90))
        let turns = try await readProject { try current.matching(request.query) }
        guard !Task.isCancelled, isCurrent(source), filter == request.query else { return }
        search = (request, turns)
      } catch { return }
    }
  }
}

private struct DiffReview: View {
  let chat: Chat
  let history: Bool
  let root: URL
  let revision: Int
  private struct Source: Hashable {
    let directory: URL
    let revision: Int
  }
  @State private var repo: URL?
  @State private var listing: (source: Source, changes: [Change], total: Int, failure: String?)?
  @State private var selected: Change?
  @State private var returningTo: Change.ID?
  @State private var filter = GitChangeFilter()
  private var directory: URL { repo ?? root }
  var body: some View {
    if history {
      EditHistory(chat: chat).id(chat.sessionID)
    } else {
      workspace
    }
  }

  @ViewBuilder private var workspace: some View {
    let request = Source(directory: directory, revision: revision)
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(directory.lastPathComponent).font(.headline).lineLimit(1).help(directory.path)
        Spacer()
        Button("选择仓库") {
          let panel = NSOpenPanel()
          panel.canChooseFiles = false
          panel.canChooseDirectories = true
          if panel.runModal() == .OK, let url = panel.url {
            repo = url.resolvingSymlinksInPath()
            selected = nil
            returningTo = nil
            filter = GitChangeFilter()
          }
        }.controlSize(.small)
      }
      if let listing, listing.source == request {
        if let failure = listing.failure {
          Text(failure).foregroundStyle(.secondary)
        } else if let selected {
          GitPatch(directory: directory, project: root, change: selected) {
            returningTo = selected.id
            self.selected = nil
          }.id(selected.id).id(request)
        } else if listing.total == 0 {
          Label("工作区干净", systemImage: "checkmark.circle").foregroundStyle(.secondary)
        } else {
          if listing.total > listing.changes.count {
            Text("共 \(listing.total) 项改动，仅显示和筛选前 \(listing.changes.count) 项。请在 Git 客户端查看全部改动。")
              .font(.caption).foregroundStyle(.secondary)
          }
          GitChangeList(changes: listing.changes, filter: $filter, returningTo: returningTo) {
            selected = $0
          }.id(request)
        }
      } else {
        ProgressView().controlSize(.small).accessibilityLabel("正在读取工作区改动")
      }
      Spacer(minLength: 0)
    }.onChange(of: filter) { _, _ in returningTo = nil }
    .task(id: request) {
      do {
        // A refresh may stage or remove a previously untracked file. Never
        // request the new diff with the previous two-letter status.
        let previous = selected
        let retained = listing?.source.directory == request.directory ? previous : nil
        let (files, match) = try await readProject { [filter] in
          let result = try ProjectReader.changes(request.directory)
          return (result, retained.flatMap { filter.refresh($0, in: result.items) })
        }
        guard !Task.isCancelled, request.directory == directory else { return }
        if selected?.id == previous?.id { selected = match }
        listing = (request, files.items, files.total, nil)
      } catch {
        if !Task.isCancelled && request.directory == directory {
          selected = nil
          listing = (request, [], 0, error.localizedDescription)
        }
      }
    }
  }
}

struct InspectorPane: View {
  @ObservedObject var chat: Chat
  @Binding var selection: InspectorTab?
  var coversMessages = false
  var tab: InspectorTab { selection ?? .files }
  func close() { selection = nil }
  @State private var revision = 0
  @State private var history = false
  var body: some View {
    let root = URL(fileURLWithPath: chat.projectDirectory, isDirectory: true).resolvingSymlinksInPath()
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        if tab == .activity {
          Label(tab.rawValue, systemImage: tab.icon).font(.headline)
        } else {
          Picker("文件视图", selection: $selection) {
            Text("文件").tag(Optional(InspectorTab.files))
            Text("差异").tag(Optional(InspectorTab.diff))
          }.labelsHidden().pickerStyle(.segmented)
        }
        Spacer()
        if tab == .files || (tab == .diff && !(chat.codex && history)) {
          Button {
            revision += 1
          } label: {
            Image(systemName: "arrow.clockwise")
          }.help("刷新")
        }
        Button(action: close) {
          Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.secondary)
        }.help("关闭面板")
      }.buttonStyle(.plain)
      Divider()
      switch tab {
      case .activity:
        LiveActivityFeed(chat: chat)
      // A symlink used as the working directory can be repointed while
      // the inspector is open. Its previous subfolder no longer belongs here.
      case .files: FileBrowser(root: root, revision: revision, chat: chat).id(root)
      case .diff:
        #if !LEGACY_TURN_DIFF
          TurnDiffButton(patch: chat.turnDiff, chat: chat).id(chat.id)
        #endif
        if chat.codex {
          VStack(alignment: .leading, spacing: 6) {
            Picker("差异来源", selection: $history) {
              Text("Git 工作区").tag(false)
              Text("会话历史").tag(true)
            }.labelsHidden().pickerStyle(.segmented)
            #if !LEGACY_CORE
              if history && !chat.historyCursor.isEmpty {
                Button(chat.loadingOlder ? "正在载入…" : chat.olderError.isEmpty ? "载入更早消息" : "重试载入") {
                  Task { await chat.older() }
                }.font(.callout).buttonStyle(.link).help(chat.olderError)
                  .disabled(!chat.ready || chat.loadingOlder || !chat.historyReady)
              }
            #endif
          }
        }
        ReviewPane(chat: chat) {
          DiffReview(chat: chat, history: chat.codex && history, root: root, revision: revision)
        }.id(root).id(Data(chat.sessionID.utf8)).id(chat.id)
      }
      Spacer(minLength: 0)
    }.padding(15).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .background {
        // On a narrow window the panel floats over selectable code, links
        // and message bubbles. Give the text its own reading surface while
        // keeping the native material at the edges and on wide layouts.
        if coversMessages {
          RoundedRectangle(cornerRadius: 20, style: .continuous)
            .fill(Color(nsColor: .windowBackgroundColor).opacity(0.95))
            .overlay {
              RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(.primary.opacity(0.12), lineWidth: 0.5)
            }
            .shadow(color: .black.opacity(0.13), radius: 12, y: 3)
        }
      }
      .chrome(20)
      .onChange(of: chat.running) { _, running in if !running { revision += 1 } }
  }
}
#endif
