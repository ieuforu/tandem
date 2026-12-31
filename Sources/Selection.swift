import AppKit
import os
import CoreText
import SwiftUI

#if LIVE
  @testable import TandemCore
#endif

// Xcode 26 imports the older AppKit case names.
#if compiler(<6.4)
  private extension NSTextTable.LayoutAlgorithm {
    static var fixed: Self { .fixedLayoutAlgorithm }
  }
  private extension NSTextBlock.ValueType {
    static var absolute: Self { .absoluteValueType }
  }
#endif

// The accessory belongs to the scroll container. A selected code line can
// sit in its own horizontal scroll view, so a row overlay would be clipped.
private struct CommentPill: View {
  let action: () -> Void
  var body: some View {
    Button(action: action) {
      HStack(spacing: 5) {
        Image(systemName: "bubble.left.fill").font(.system(size: 11))
        Text("引用选区").font(.system(size: 13, weight: .medium))
      }.frame(width: 102, height: 30).contentShape(Capsule())
    }.buttonStyle(.plain)
      .background { ChromeSurface(Capsule(), interactive: true) }
      .help("引用所选内容到输入框").accessibilityLabel("引用选中内容")
  }
}

@MainActor final class SelectionAccessory {
  private weak var owner: SelectionView?
  private(set) var bubble: NSView?
  func dismiss(from view: SelectionView? = nil) {
    if let view, owner !== view { return }
    bubble?.removeFromSuperview()
    bubble = nil
    owner = nil
  }
  func show(_ source: SelectionView, in container: FeedContainer, bounds: NSRect) {
    guard let feed = container.scroll, !feed.isHiddenOrHasHiddenAncestor,
      bounds.intersects(container.bounds)
    else {
      dismiss()
      return
    }
    dismiss()
    owner = source
    let pill = NSHostingView(rootView: CommentPill { [weak source] in source?.quoteSelection() })
    pill.sizingOptions = []
    let x = min(container.bounds.width - 109, max(7, bounds.midX - 51))
    let proposed = bounds.minY > 91 ? bounds.minY - 36 : bounds.maxY + 6
    let y = max(54, min(proposed, container.bounds.height - feed.footer - 38))
    pill.frame = NSRect(x: floor(x), y: floor(y), width: 102, height: 30)
    container.addSubview(pill)
    bubble = pill
  }
}

struct ReplyDocument: Hashable {
  enum Format: Hashable {
    case html, markdown, patch, text, source, pdf

    fileprivate static let sourceNames: Set<String> = [
      "makefile", "gnumakefile", "dockerfile", "containerfile", "justfile", "gemfile", "rakefile",
      "podfile", "procfile", "jenkinsfile", ".gitignore", ".gitattributes", ".gitmodules",
      ".dockerignore", ".editorconfig", ".env", ".eslintrc", ".prettierrc", ".clang-format",
    ]

    init?(_ url: URL) {
      switch url.pathExtension.lowercased() {
      case "html", "htm": self = .html
      case "md", "markdown": self = .markdown
      case "patch", "diff": self = .patch
      case "txt", "log": self = .text
      case "pdf": self = .pdf
      case "swift", "swiftinterface", "m", "mm", "c", "cc", "cpp", "cxx", "h", "hh", "hpp", "hxx",
        "rs", "go", "java", "kt", "kts", "scala", "cs", "fs", "dart", "zig", "rb", "py", "pyi",
        "php", "lua", "pl", "r", "ex", "exs", "hs", "js", "jsx", "mjs", "cjs", "ts", "tsx", "mts",
        "cts", "vue", "svelte", "astro", "css", "scss", "sass", "less", "sh", "bash", "zsh", "fish",
        "ps1", "sql", "graphql", "proto", "json", "jsonc", "json5", "jsonl", "xml", "yaml", "yml",
        "toml", "ini", "conf", "cfg", "properties", "plist", "strings", "xcconfig", "cmake", "gradle":
        self = .source
      case _ where Self.sourceNames.contains(url.lastPathComponent.lowercased()): self = .source
      default: return nil
      }
    }

    var icon: String {
      switch self {
      case .html: "macwindow"
      case .markdown, .text: "doc.text"
      case .patch: "plus.forwardslash.minus"
      case .source: "chevron.left.forwardslash.chevron.right"
      case .pdf: "doc.richtext"
      }
    }
  }

  let file: URL
  let root: URL
  let format: Format
  let line: Int?
  let column: Int?

  init(file: URL, root: URL, format: Format, line: Int? = nil, column: Int? = nil) {
    self.file = file
    self.root = root
    self.format = format
    self.line = line
    self.column = column
  }
}

// SwiftUI and TextKit share one link policy. Never launch a local file.
enum ReplyLink: Equatable {
  case external(URL)
  case folder(URL)
  case reveal(URL)
  case image(URL)
  case document(ReplyDocument)

  enum Preview: Hashable, Identifiable {
    case image(URL)
    case document(ReplyDocument)
    case unavailable
    var id: Self { self }
  }

  var previewFile: URL? {
    switch self {
    case .image(let file): file
    case .document(let document): document.file
    default: nil
    }
  }

  // Parse without touching the filesystem. Rendering, missing-file feedback
  // and clicks must recognize the same links, including names like File.swift:12.
  fileprivate struct LocalReference {
    let literal: String
    let path: String
    let line: Int?
    let column: Int?
    var hint: URL { URL(filePath: path, directoryHint: .notDirectory) }

    init?(_ url: URL) {
      guard url.user == nil, url.password == nil, url.port == nil,
        url.host?.isEmpty != false || (url.isFileURL && url.host?.lowercased() == "localhost")
      else { return nil }
      // Foundation treats the filename in "File.swift:12:3" as a scheme.
      // Allow only a filename followed entirely by a numeric position.
      let scheme = url.isFileURL ? nil : url.scheme
      literal = scheme == nil ? url.path : url.absoluteString
      guard !literal.isEmpty, !literal.utf8.contains(0) else { return nil }
      let location: (Substring, Substring?)?
      if literal.contains(":"), let suffix = literal.firstMatch(of: /:([0-9]+)(?::([0-9]+))?\z/) {
        path = String(literal[..<suffix.range.lowerBound])
        location = (suffix.1, suffix.2)
      } else {
        path = literal
        let fragment = url.fragment(percentEncoded: false)
        location = fragment?.wholeMatch(of: /[Ll]([0-9]+)(?:[Cc:]([0-9]+))?(?:-[Ll]?[0-9]+(?:[Cc:][0-9]+)?)?/)
          .map { ($0.1, $0.2) }
      }
      if let scheme {
        guard path == scheme,
          scheme.contains(".") || ReplyDocument.Format.sourceNames.contains(scheme.lowercased())
        else { return nil }
      }
      func positive(_ digits: Substring) -> Int? {
        guard let number = Int(digits), number > 0 else { return nil }
        return number
      }
      line = location.flatMap { positive($0.0) }
      column = line == nil ? nil : location?.1.flatMap(positive)
    }
  }

  // A code span such as Sources/App.swift:42 can work without a Markdown
  // destination. Never probe the disk during layout or turn commands into links.
  static func sourceLocation(_ text: String) -> URL? {
    guard text.utf8.count <= 4096, text.contains(":") || text.contains("#L"),
      !text.contains("://"), !text.contains(where: { $0.isWhitespace }),
      let url = URL(string: text), let ref = LocalReference(url), ref.line != nil,
      ReplyDocument.Format(ref.hint) == .source else { return nil }
    return url
  }

  init?(_ url: URL, project: String?) {
    if let scheme = url.scheme?.lowercased(), ["https", "http", "mailto"].contains(scheme) {
      self = .external(url)
      return
    }
    guard let project, project.hasPrefix("/"), !project.utf8.contains(0), let ref = LocalReference(url)
    else { return nil }
    let root = URL(fileURLWithPath: project, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
    func existing(_ name: String) -> (URL, Bool)? {
      let path = name == "~" || name.hasPrefix("~/") ? (name as NSString).expandingTildeInPath : name
      var directory: ObjCBool = false
      guard !path.isEmpty, let file = ProjectReader.local(path, root: root, includingRoot: true),
        FileManager.default.fileExists(atPath: file.path, isDirectory: &directory),
        directory.boolValue || !file.path.utf8.elementsEqual(root.path.utf8) else { return nil }
      return (file, directory.boolValue)
    }
    // A real filename may end with a colon and digits. Give it priority.
    let exact = ref.literal == ref.path ? nil : existing(ref.literal)
    guard let (file, directory) = exact ?? existing(ref.path) else { return nil }
    if directory {
      // Packages are directories too. Keep the Finder selection behavior for them.
      let package = (try? file.resourceValues(forKeys: [.isPackageKey]))?.isPackage
      self = package == false ? .folder(file) : .reveal(file)
    } else if Picture.extensions.contains(file.pathExtension.lowercased()) {
      self = .image(file)
    } else if let format = ReplyDocument.Format(file) {
      self = .document(ReplyDocument(file: file, root: root, format: format,
        line: exact == nil ? ref.line : nil, column: exact == nil ? ref.column : nil))
    } else {
      self = .reveal(file)
    }
  }

  @MainActor static func action(project: String?,
    openFolder: @escaping @MainActor (URL) -> Bool = {
      NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: $0.path)
    }, preview: @escaping (Preview) -> Void
  ) -> OpenURLAction {
    OpenURLAction { url in
      switch Self(url, project: project) {
      case .image(let file): preview(.image(file))
      case .document(let document): preview(.document(document))
      case .external(let link):
        guard NSWorkspace.shared.open(link) else { NSSound.beep(); return .discarded }
      case .folder(let folder):
        guard openFolder(folder) else { NSSound.beep(); return .discarded }
      case .reveal(let file):
        NSWorkspace.shared.activateFileViewerSelecting([file])
      case nil:
        guard let hint = LocalReference(url)?.hint,
          Picture.extensions.contains(hint.pathExtension.lowercased()) || ReplyDocument.Format(hint) != nil
        else { NSSound.beep(); return .discarded }
        preview(.unavailable)
      }
      return .handled
    }
  }
}

private extension NSAttributedString.Key {
  static let alignmentTab = NSAttributedString.Key("Tandem.alignmentTab")
  static let linkDecoration = NSAttributedString.Key("Tandem.linkDecoration")
}

// Markdown blocks keep their own TextKit storage. Only adjacent text runs
// belong to a drag, including when a long answer spans several mounted rows.
struct ReplyPosition {
  let section: Int
  let line: Int
  let breaks: Int
  let last: Bool
  let marker: String
}

@MainActor private final class ReplyDrag {
  private struct Part {
    weak var view: SelectionView?
    var range = NSRange(location: 0, length: 0)
  }
  private var parts: [Part]
  private let start: Int
  private let anchor: Int
  private var end: Int
  var extended: Bool { start != end }

  init?(_ source: SelectionView, event: NSEvent) {
    guard source.position != nil, event.clickCount == 1,
      event.modifierFlags.intersection([.shift, .option, .control, .command]).isEmpty,
      let window = source.window else { return nil }
    // A wide table lives inside its own horizontal clip. Resolve the same
    // conversation as its surrounding prose, even for a drag starting there.
    var scroll = source.enclosingScrollView
    while let inner = scroll, !(inner is FeedScroll) { scroll = inner.superview?.enclosingScrollView }
    guard let feed = scroll as? FeedScroll else { return nil }
    let offset = source.insertion(at: event.locationInWindow)
    // Keep native link clicks, drag-and-drop and word selection.
    guard !NSLocationInRange(offset, source.selectedRange()) else { return nil }
    if let storage = source.textStorage, offset < storage.length,
      storage.attribute(.link, at: offset, effectiveRange: nil) != nil { return nil }
    let views = feed.selectionNeighbors(of: source)
    guard views.count > 1, let index = views.firstIndex(of: source),
      window.makeFirstResponder(source) else { return nil }
    parts = views.map { Part(view: $0) }
    start = index
    end = index
    anchor = offset
    for view in views { view.participant = self }
  }

  // Only the anchor is first responder. Draw the other fragments using
  // temporary attributes, without editing text or changing layout.
  private func highlight(_ i: Int, _ range: NSRange) {
    let old = parts[i].range
    guard old != range, let view = parts[i].view else { return }
    parts[i].range = range
    if i == start {
      view.setSelectedRange(range)
    } else if let layout = view.layoutManager, let storage = view.textStorage {
      // Forward drags keep a common prefix, reverse drags a common suffix.
      // Leave it painted instead of invalidating a whole paragraph or table
      // on every mouse move. A changed document can also move both ends.
      var erase = NSIntersectionRange(old, NSRange(location: 0, length: storage.length))
      var paint = range
      if erase.location == paint.location {
        let edge = min(erase.upperBound, paint.upperBound)
        erase = NSRange(edge..<erase.upperBound)
        paint = NSRange(edge..<paint.upperBound)
      } else if erase.upperBound == paint.upperBound {
        let edge = max(erase.location, paint.location)
        erase = NSRange(erase.location..<edge)
        paint = NSRange(paint.location..<edge)
      }
      if erase.length > 0 {
        layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: erase)
      }
      if paint.length > 0 {
        let color = view.window?.isKeyWindow == true
          ? NSColor.selectedTextBackgroundColor : NSColor.unemphasizedSelectedTextBackgroundColor
        layout.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: paint)
      }
    }
  }

  func clear() {
    for i in min(start, end)...max(start, end) where i != start {
      highlight(i, NSRange(location: 0, length: 0))
    }
  }

  func update(_ point: NSPoint) {
    guard let source = parts[start].view, let window = source.window else { return }
    let local = source.convert(point, from: nil)
    let step = local.y < source.bounds.minY ? -1 : 1
    var target = start
    while parts.indices.contains(target + step), let view = parts[target + step].view,
      view.participant === self, view.window === window, !view.isHiddenOrHasHiddenAncestor {
      let y = view.convert(point, from: nil).y
      if step > 0 ? y < view.bounds.minY : y >= view.bounds.maxY { break }
      target += step
    }
    guard let destination = parts[target].view else { return }
    let tip = destination.insertion(at: point)
    let low = min(start, target), high = max(start, target)
    let lower = start == target ? min(anchor, tip) : (start < target ? anchor : tip)
    let upper = start == target ? max(anchor, tip) : (start < target ? tip : anchor)
    for i in min(low, end)...max(high, end) {
      guard let view = parts[i].view else { continue }
      if i < low || i > high {
        highlight(i, NSRange(location: 0, length: 0))
        continue
      }
      let limit = view.textStorage?.length ?? 0
      let from = i == low ? min(lower, limit) : 0
      let to = i == high ? min(upper, limit) : limit
      highlight(i, NSRange(location: from, length: to - from))
    }
    end = target
  }

  func text() -> String? {
    guard extended else { return nil }
    var result = ""
    for i in min(start, end)...max(start, end) {
      let range = parts[i].range
      guard let view = parts[i].view, view.participant === self, view.window != nil, !view.isHiddenOrHasHiddenAncestor,
        let position = view.position, NSMaxRange(range) <= view.string.utf16.count else { return nil }
      guard range.length > 0 else { continue }
      if !result.isEmpty { result += String(repeating: "\n", count: position.breaks) }
      if range.location == 0 { result += position.marker }
      result += view.quotedText(in: range)
    }
    return result.isEmpty ? nil : result
  }

  func bounds(in container: FeedContainer) -> NSRect {
    var bounds = NSRect.null
    for i in min(start, end)...max(start, end) {
      guard let view = parts[i].view, view.window === container.window else { continue }
      bounds = bounds.union(view.selectionBounds(parts[i].range, in: container))
    }
    return bounds
  }
}

// Optional paint-only experiment. Ask TextKit for the exact glyphs it used
// (including font fallback and mixed-script tracking) on the first draw.
// Subsequent repaints replay those positions without a second shaping pass.
// The same NSTextView owns sizing, hit testing, selection and accessibility.
private final class ProseGlyphLayout: NSLayoutManager {
  private struct Run {
    let font: NSFont
    let glyphs: [CGGlyph]
    let positions: [CGPoint]
  }
  private var runs = [Run]()
  private var recording = false
  private var geometry: CGRect?
  var settled = false
  #if MARKDOWN_TEST
    private(set) var replays = 0
  #endif

  override func invalidateLayout(forCharacterRange range: NSRange, actualCharacterRange actual: NSRangePointer?) {
    geometry = nil
    super.invalidateLayout(forCharacterRange: range, actualCharacterRange: actual)
  }

  override func processEditing(for storage: NSTextStorage, edited mask: NSTextStorageEditActions,
    range: NSRange, changeInLength delta: Int, invalidatedRange invalid: NSRange) {
    runs.removeAll()
    geometry = nil
    super.processEditing(for: storage, edited: mask, range: range, changeInLength: delta, invalidatedRange: invalid)
  }

  override func showCGGlyphs(_ glyphs: UnsafePointer<CGGlyph>, positions: UnsafePointer<CGPoint>,
    count: Int, font: NSFont, textMatrix: CGAffineTransform, attributes: [NSAttributedString.Key: Any],
    in context: CGContext) {
    if recording {
      // Color bitmap fonts and transformed runs have different drawing
      // semantics. Never replay only part of a paragraph.
      if runs.count >= 64 || textMatrix != CGAffineTransform(scaleX: 1, y: -1)
        || CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs) {
        recording = false
      } else {
        runs.append(Run(font: font, glyphs: Array(UnsafeBufferPointer(start: glyphs, count: count)),
          positions: UnsafeBufferPointer(start: positions, count: count).map { CGPoint(x: $0.x, y: -$0.y) }))
      }
    }
    super.showCGGlyphs(glyphs, positions: positions, count: count, font: font, textMatrix: textMatrix,
      attributes: attributes, in: context)
  }

  @MainActor func paint(_ view: SelectionView) -> Bool {
    guard settled, let container = view.textContainer, let storage = textStorage,
      (1...1024).contains(storage.length), !view.selectingText, !view.participatesInDrag,
      view.selectedRanges.count == 1, view.selectedRange().length == 0, !view.hasMarkedText(),
      !NSWorkspace.shared.isVoiceOverEnabled, let context = NSGraphicsContext.current?.cgContext else { return false }
    var range = NSRange()
    guard temporaryAttributes(atCharacterIndex: 0, effectiveRange: &range).isEmpty,
      range.length == storage.length else { return false }
    let key = CGRect(origin: view.textContainerOrigin, size: container.containerSize)
    if geometry != key {
      runs.removeAll(keepingCapacity: true)
      recording = true
      drawGlyphs(forGlyphRange: glyphRange(for: container), at: key.origin)
      if !recording { runs.removeAll() }
      recording = false
      geometry = key
      return true
    }
    guard !runs.isEmpty else { return false }
    #if MARKDOWN_TEST
      replays += 1
    #endif
    let matrix = context.textMatrix
    context.saveGState()
    context.scaleBy(x: 1, y: -1)
    context.setFillColor(NSColor.labelColor.cgColor)
    for run in runs {
      CTFontDrawGlyphs(run.font, run.glyphs, run.positions, run.glyphs.count, context)
    }
    context.restoreGState()
    context.textMatrix = matrix
    return true
  }
}

// Paint a bounded range from a fixed-pitch document. Its original NSTextView
// retains the full text and remains the authority for selection, hit testing,
// find and accessibility. The fragment never estimates preceding glyph origins.
@MainActor final class TextFragmentSurface {
  private let page = NSTextStorage()
  private let manager = NSLayoutManager()
  private let box = NSTextContainer()
  private var rendered: NSRange?
  private weak var owner: NSTextStorage?

  init() {
    manager.backgroundLayoutEnabled = false
    box.lineFragmentPadding = 0
    page.addLayoutManager(manager)
    manager.addTextContainer(box)
  }

  // The host drops its surface on text edits. Temporary syntax colors may
  // change independently of the text, so refresh only the visible runs.
  func draw(storage: NSTextStorage, range: NSRange, origin: NSPoint, width: CGFloat,
    source: NSLayoutManager? = nil) {
    if rendered != range || owner !== storage {
      page.setAttributedString(storage.attributedSubstring(from: range))
      owner = storage
      rendered = range
    }
    if box.containerSize.width != width {
      box.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
    }
    if let source {
      var index = range.location
      while index < NSMaxRange(range) {
        var span = NSRange()
        let attributes = source.temporaryAttributes(atCharacterIndex: index, effectiveRange: &span)
        let end = min(NSMaxRange(span), NSMaxRange(range))
        guard end > index else { break }
        manager.setTemporaryAttributes(attributes,
          forCharacterRange: NSRange(location: index - range.location, length: end - index))
        index = end
      }
    }
    let glyphs = manager.glyphRange(for: box)
    manager.drawBackground(forGlyphRange: glyphs, at: origin)
    manager.drawGlyphs(forGlyphRange: glyphs, at: origin)
  }
}

@MainActor final class SelectionView: NSTextView {
  fileprivate var selectingText: Bool { selecting }
  #if MARKDOWN_TEST
    var glyphReplays: Int { (layoutManager as? ProseGlyphLayout)?.replays ?? 0 }
  #endif
  // A view initialized with an external text container doesn't own its storage.
  fileprivate var preparedStorage: NSTextStorage?
  #if SCROLL_TEST || MARKDOWN_TEST
    var usedPreparedStorage: Bool { preparedStorage != nil }
  #endif
  #if SCROLL_TEST
    var preparedLength = 0
    var handoffMS = 0.0
    var measuredMS = 0.0
    private(set) var firstDrawSpan: Range<UInt64>?
    var firstDrawMS: Double? { firstDrawSpan.map { Double($0.upperBound - $0.lowerBound) / 1e6 } }
  #endif
  private weak var activeContainer: FeedContainer?
  var project: String?
  var openReplyURL: OpenURLAction?
  var isCode = false
  private var selecting = false
  var isTable = false
  var tabularRows = 0
  fileprivate var tableRowStarts = [Int]()
  fileprivate var tableSurface: TextFragmentSurface?
  #if MARKDOWN_TEST
    private(set) var lastTableDraw: Range<Int>?
  #endif
  static var rowPadding: CGFloat { ReadingPreferences.shared.style.tablePadding }
  static let headerTop: CGFloat = 7
  static let headerBottom: CGFloat = 8
  static var rowHeight: CGFloat { ReadingPreferences.shared.style.tableLineHeight + 1 + 2 * rowPadding }
  // The first row is shallower. Keep measurement, rules and scroll anchoring
  // in sync when a live block table settles into the fixed-pitch layout.
  static func tableOffset(_ row: Int) -> CGFloat {
    row == 0 ? 0 : CGFloat(row) * rowHeight + headerBottom - rowPadding
  }
  static func tableHeight(_ count: Int) -> CGFloat {
    tableOffset(count) + headerTop - rowPadding
  }
  static func tableRule(_ row: Int) -> NSColor {
    // TextKit may resolve a cached block border before the view receives
    // its appearance. Neutral ink remains visible on both backgrounds.
    .gray.withAlphaComponent(row == 1 ? 0.38 : 0.20)
  }

  // Reading anchors use the same offsets as fragment painting. Asking
  // TextKit for a distant glyph here would defeat the bounded draw path.
  struct IndexedRows {
    let starts: [Int]
    let pitch: CGFloat
    let headerAdjustment: CGFloat
    func top(_ row: Int) -> CGFloat { row == 0 ? 0 : CGFloat(row) * pitch + headerAdjustment }
    func at(y: CGFloat) -> Int {
      max(0, min(starts.count - 1, Int(floor((y - headerAdjustment) / pitch))))
    }
    func at(character: Int) -> Int {
      var lower = 0, upper = starts.count
      while lower + 1 < upper {
        let middle = (lower + upper) / 2
        if starts[middle] <= character { lower = middle } else { upper = middle }
      }
      return lower
    }
  }

  var indexedRows: IndexedRows? {
    if let codeRows { return IndexedRows(starts: codeRows.starts, pitch: codeRows.pitch, headerAdjustment: 0) }
    guard tabularRows > 0, tableRowStarts.count == tabularRows else { return nil }
    return IndexedRows(starts: tableRowStarts, pitch: Self.rowHeight, headerAdjustment: Self.headerBottom - Self.rowPadding)
  }

  fileprivate var codeRows: CodeRowIndex?
  fileprivate(set) var codeLineStarts = [CGFloat]()

  // Otherwise even attaching a large NSTextView to the view hierarchy can
  // synchronously lay out everything before our visible fragment is drawn.
  override func setNeedsDisplay(_ invalidRect: NSRect, avoidAdditionalLayout flag: Bool) {
    super.setNeedsDisplay(invalidRect, avoidAdditionalLayout: flag || codeRows != nil
      || (tabularRows >= 64 && tableRowStarts.count == tabularRows))
  }
  fileprivate(set) var codeGutter: CGFloat = 0 {
    didSet {
      if codeGutter != oldValue {
        invalidateTextContainerOrigin()
        needsDisplay = true
      }
    }
  }
  override var textContainerOrigin: NSPoint {
    var origin = super.textContainerOrigin
    // The backing view begins inside a much taller document. TextKit
    // converts document glyph positions into this view's local space.
    if superview is ParagraphViewport { origin.y = bounds.minY - frame.minY }
    origin.x += codeGutter
    return origin
  }
  fileprivate static var numberStyle: [NSAttributedString.Key: Any] {
    [.font: ReadingPreferences.shared.style.mono(), .foregroundColor: NSColor.secondaryLabelColor]
  }
  private func drawCodeNumbers(in dirty: NSRect) {
    let region = bounds.intersection(dirty)
    guard !region.isEmpty, region.minX < codeGutter else { return }
    let origin = textContainerOrigin
    var lo = 0, hi = codeLineStarts.count
    while lo < hi {
      let mid = (lo + hi) / 2
      if origin.y + codeLineStarts[mid] < region.minY { lo = mid + 1 } else { hi = mid }
    }
    let attributes = Self.numberStyle
    for i in max(0, lo - 1)..<codeLineStarts.count {
      let y = origin.y + codeLineStarts[i]
      if y >= region.maxY { break }
      let label = String(i + 1) as NSString
      let x = origin.x - 12 - label.size(withAttributes: attributes).width
      label.draw(at: NSPoint(x: x, y: y), withAttributes: attributes)
    }
  }

  // Core Animation may synchronously compile Metal glyph pipelines while
  // committing a large, newly attached reply. For a prepared paragraph only,
  // paint its bounded viewport with TextKit and hand CA a finished surface.
  // Never allocate a bitmap for a full document or an unbounded print view.
  private var paintNatively = false
  override var wantsUpdateLayer: Bool {
    !paintNatively && preparedStorage != nil && superview is ParagraphViewport
      ? true : super.wantsUpdateLayer
  }
  override func updateLayer() {
    guard let layer, preparedStorage != nil, superview is ParagraphViewport,
      !paintNatively else { super.updateLayer(); return }
    let scale = window?.backingScaleFactor ?? 1
    guard !bounds.isEmpty, scale > 0 else { return }
    let width = ceil(bounds.width * scale), height = ceil(bounds.height * scale)
    guard width * height <= 8_388_608, let color = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(data: nil, width: Int(width), height: Int(height), bitsPerComponent: 8,
        bytesPerRow: 0, space: color, bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
          | CGImageAlphaInfo.premultipliedFirst.rawValue) else {
      paintNatively = true
      layer.contents = nil
      needsDisplay = true
      return
    }
    context.translateBy(x: 0, y: height)
    context.scaleBy(x: scale, y: -scale)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
    draw(bounds)
    NSGraphicsContext.restoreGraphicsState()
    layer.contentsScale = scale
    layer.contents = context.makeImage()
  }
  private func drawTableRows(start: Int, end: Int) -> Bool {
    #if MARKDOWN_TEST
      lastTableDraw = nil
    #endif
    guard tabularRows >= 64, tableRowStarts.count == tabularRows,
      !selecting, !participatesInDrag, selectedRanges.count == 1,
      selectedRange().length == 0, !NSWorkspace.shared.isVoiceOverEnabled,
      let storage = textStorage, let width = textContainer?.containerSize.width, width > 0
    else { return false }
    // Round outwards to reuse a page across small wheel deltas. Include
    // the row overlapping the dirty edge, without its trailing newline.
    let first = ((start - 1) / 8) * 8
    let last = min(tabularRows, ((end + 7) / 8) * 8)
    let lo = tableRowStarts[first]
    let hi = last == tabularRows ? storage.length : tableRowStarts[last] - 1
    guard lo < hi, hi <= storage.length else { return false }
    let page = tableSurface ?? TextFragmentSurface()
    tableSurface = page
    var origin = textContainerOrigin
    origin.y += Self.tableOffset(first)
    page.draw(storage: storage, range: NSRange(location: lo, length: hi - lo), origin: origin, width: width)
    #if MARKDOWN_TEST
      lastTableDraw = first..<last
    #endif
    return true
  }

  override func draw(_ dirtyRect: NSRect) {
    if tabularRows > 0 {
      let h = Self.rowHeight
      let start = max(1, min(tabularRows, Int(floor(dirtyRect.minY / h))))
      let end = max(start, min(tabularRows, 1 + Int(ceil(dirtyRect.maxY / h))))
      let pixel = 1 / (window?.backingScaleFactor ?? 1)
      for i in start..<end {
        Self.tableRule(i).setFill()
        NSRect(x: 0, y: Self.tableHeight(i), width: bounds.width, height: pixel).fill()
      }
      if drawTableRows(start: start, end: end) { return }
    }
    #if SCROLL_TEST
      if usedPreparedStorage && firstDrawSpan == nil {
        let start = ScrollProbe.now()
        super.draw(dirtyRect)
        firstDrawSpan = start..<ScrollProbe.now()
        return
      }
    #endif
    // NSTextView can clip its drawing context to the text container.
    // Draw the margin first, including any prefetched dirty fragments.
    if codeGutter > 0 { drawCodeNumbers(in: dirtyRect) }
    if let codeRows, !selecting, !participatesInDrag, selectedRanges.count == 1,
      selectedRange().length == 0, !NSWorkspace.shared.isVoiceOverEnabled {
      codeRows.draw(self, dirty: dirtyRect)
      return
    }
    if let prose = layoutManager as? ProseGlyphLayout, prose.paint(self) { return }
    super.draw(dirtyRect)
  }

  // TextKit treats element.IsLoaded as one word. In a code block a double
  // click should pick just the identifier under the pointer.
  override func selectionRange(
    forProposedRange proposed: NSRange,
    granularity: NSSelectionGranularity
  ) -> NSRange {
    let standard = super.selectionRange(forProposedRange: proposed, granularity: granularity)
    guard isCode, granularity == .selectByWord, proposed.length <= 1 else { return standard }
    let text = string, scalars = text.unicodeScalars
    guard (0..<text.utf16.count).contains(proposed.location),
      let hit = String.Index(utf16Offset: proposed.location, in: text).samePosition(in: scalars),
      scalars[hit].properties.isXIDContinue
    else { return standard }
    var start = hit
    while start > scalars.startIndex {
      let prior = scalars.index(before: start)
      guard scalars[prior].properties.isXIDContinue else { break }
      start = prior
    }
    let end = scalars[hit...].firstIndex { !$0.properties.isXIDContinue } ?? scalars.endIndex
    // A scalar such as a variation selector may belong to an emoji.
    guard start.samePosition(in: text) != nil, end.samePosition(in: text) != nil else { return standard }
    return NSRange(start..<end, in: text)
  }

  // A live table can switch between paragraph cells and tab stops as rows
  // arrive. Only join the drag chain when its text offsets are stable.
  fileprivate var streamingTable = false
  var readingPosition: ReplyPosition?
  var position: ReplyPosition? { isCode || streamingTable ? nil : readingPosition }
  private var drag: ReplyDrag?
  fileprivate weak var participant: ReplyDrag?
  var hasExtendedSelection: Bool { drag?.extended == true }
  var participatesInDrag: Bool { participant != nil }

  // AppKit resigns a hidden page's first responder. Keep the ranges without
  // retaining the view, TextKit storage or a second copy of the reply.
  struct Bookmark {
    fileprivate let ranges: [NSValue]
    fileprivate let affinity: NSSelectionAffinity
    fileprivate let signature: Int
  }
  private func signature(of ranges: [NSValue]) -> Int? {
    guard let storage = textStorage else { return nil }
    var hash = Hasher()
    hash.combine(isCode)
    hash.combine(isTable)
    for value in ranges {
      let range = value.rangeValue
      guard range.location != NSNotFound, NSMaxRange(range) <= storage.length else { return nil }
      // Hash the literal bytes. Canonical equivalence can change UTF-16 offsets.
      var text = quotedText(in: range)
      text.withUTF8 { hash.combine(bytes: UnsafeRawBufferPointer($0)) }
    }
    return hash.finalize()
  }
  func bookmark() -> Bookmark? {
    guard !selecting, !hasExtendedSelection, selectedRange().length > 0,
      let signature = signature(of: selectedRanges) else { return nil }
    return Bookmark(ranges: selectedRanges, affinity: selectionAffinity, signature: signature)
  }
  func restore(_ bookmark: Bookmark) -> Bool {
    guard !isHiddenOrHasHiddenAncestor, signature(of: bookmark.ranges) == bookmark.signature,
      let window, window.makeFirstResponder(self) else { return false }
    setSelectedRanges(bookmark.ranges, affinity: bookmark.affinity, stillSelecting: false)
    return true
  }

  fileprivate func insertion(at point: NSPoint) -> Int {
    let local = convert(point, from: nil)
    if local.y < bounds.minY { return 0 }
    let limit = textStorage?.length ?? 0
    if local.y >= bounds.maxY { return limit }
    return min(characterIndexForInsertion(at: local), limit)
  }

  private func clearDrag() {
    drag?.clear()
    drag = nil
  }

  override func mouseDown(with event: NSEvent) {
    clearDrag()
    selecting = true
    activeContainer?.accessory.dismiss(from: self)
    if let group = ReplyDrag(self, event: event) {
      drag = group
      setSelectedRange(NSRange(location: insertion(at: event.locationInWindow), length: 0))
      return
    }
    super.mouseDown(with: event)
    selecting = false
    presentSelection()
  }
  override func mouseDragged(with event: NSEvent) {
    guard selecting, let drag else { super.mouseDragged(with: event); return }
    autoscroll(with: event)
    drag.update(event.locationInWindow)
  }
  override func mouseUp(with event: NSEvent) {
    guard selecting, let drag else { super.mouseUp(with: event); return }
    drag.update(event.locationInWindow)
    selecting = false
    if !drag.extended { clearDrag() }
    presentSelection()
  }
  override func copy(_ sender: Any?) {
    guard let text = drag?.text() else { super.copy(sender); return }
    _ = MessageClipboard.copy(text, to: .general)
  }
  override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
    if item.action == #selector(copy(_:)), drag?.extended == true { return true }
    return super.validateUserInterfaceItem(item)
  }
  func clearReplySelection() {
    selecting = false
    clearDrag()
    activeContainer?.accessory.dismiss(from: self)
    let range = selectedRange()
    if range.length > 0 || selectedRanges.count > 1 {
      setSelectedRange(NSRange(location: range.location, length: 0))
    }
  }
  override func keyDown(with event: NSEvent) {
    if event.keyCode == 53 {
      clearReplySelection()
      return
    }
    super.keyDown(with: event)
    presentSelection()
  }
  override func setSelectedRanges(
    _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting flag: Bool
  ) {
    if !selecting { clearDrag() }
    super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: flag)
    if !flag && !selecting && window?.firstResponder === self {
      presentSelection()
    }
  }
  override func resignFirstResponder() -> Bool {
    let done = super.resignFirstResponder()
    if done { clearReplySelection() }
    return done
  }
  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow == nil {
      participant = nil
      clearDrag()
      selecting = false
      activeContainer?.accessory.dismiss(from: self)
    }
    super.viewWillMove(toWindow: newWindow)
  }
  override func clicked(onLink link: Any, at charIndex: Int) {
    guard let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:)) else { return }
    openReplyURL?(url)
  }

  override func menu(for event: NSEvent) -> NSMenu? {
    // Hit-test the glyph, not the nearest insertion point (including
    // whitespace to the right of a line ending with a link).
    var point = convert(event.locationInWindow, from: nil)
    point.x -= textContainerOrigin.x
    point.y -= textContainerOrigin.y
    guard let manager = layoutManager, let container = textContainer, let storage = textStorage,
      manager.usedRect(for: container).contains(point) else { return super.menu(for: event) }
    let glyph = manager.glyphIndex(for: point, in: container)
    guard glyph < manager.numberOfGlyphs,
      manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(point),
      let url = storage.attribute(.link, at: manager.characterIndexForGlyph(at: glyph),
        effectiveRange: nil) as? URL, let link = ReplyLink(url, project: project), link.previewFile != nil
    else { return super.menu(for: event) }
    let menu = NSMenu()
    let title: String
    if case .image = link { title = "预览图片" } else { title = "预览文件" }
    for (name, action) in [(title, #selector(previewLinkedFile(_:))),
      ("在访达中显示", #selector(revealLinkedFile(_:)))] {
      let item = menu.addItem(withTitle: name, action: action, keyEquivalent: "")
      item.target = self
      item.representedObject = url
    }
    return menu
  }

  @objc private func previewLinkedFile(_ item: NSMenuItem) {
    if let url = item.representedObject as? URL { openReplyURL?(url) }
  }

  @objc private func revealLinkedFile(_ item: NSMenuItem) {
    guard let url = item.representedObject as? URL,
      let file = ReplyLink(url, project: project)?.previewFile else { NSSound.beep(); return }
    NSWorkspace.shared.activateFileViewerSelecting([file])
  }
  fileprivate func selectionBounds(_ range: NSRange, in container: FeedContainer) -> NSRect {
    guard range.length > 0, range.location != NSNotFound, NSMaxRange(range) <= string.utf16.count,
      !isHiddenOrHasHiddenAncestor, let layoutManager, let textContainer else { return .null }
    let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
    let rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
      .offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y).intersection(visibleRect)
    return rect.isEmpty ? .null : convert(rect, to: container)
  }
  func presentSelection() {
    activeContainer?.accessory.dismiss(from: self)
    guard selectedRange().length > 0 || drag?.extended == true else { return }
    var node = superview
    while let view = node, !(view is FeedContainer) { node = view.superview }
    guard let container = node as? FeedContainer else { return }
    let rect = drag?.bounds(in: container) ?? selectionBounds(selectedRange(), in: container)
    guard !rect.isEmpty else { return }
    activeContainer = container
    container.accessory.show(self, in: container, bounds: rect)
  }
  private static let inlineObjects = CharacterSet(charactersIn: "\u{FFFC}\u{2009}")
  override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
    let range = selectedRange()
    if type == .string, let text = drag?.text() { return pasteboard.setString(text, forType: type) }
    // Write plain text directly even for a bare code identifier. AppKit can
    // decline the default write for a selection without rich attributes.
    if type == .string, selectedRanges.count == 1, range.length > 0,
      range.location != NSNotFound, NSMaxRange(range) <= string.utf16.count
    {
      return pasteboard.setString(quotedText(in: range), forType: type)
    }
    return super.writeSelection(to: pasteboard, type: type)
  }

  // TextKit separates table cells with paragraph breaks. Restore tabs for
  // cells from the same row and omit the last selected cell's terminator.
  func quotedText(in range: NSRange) -> String {
    let source = string as NSString
    func original(_ span: NSRange) -> String {
      let raw = source.substring(with: span)
      guard raw.rangeOfCharacter(from: Self.inlineObjects) != nil, let store = textStorage else { return raw }
      let value = NSMutableString(string: raw)
      store.enumerateAttributes(in: span, options: .reverse) { attrs, part, _ in
        let local = NSRange(location: part.location - span.location, length: part.length)
        if attrs[.linkDecoration] != nil {
          value.deleteCharacters(in: local)
        } else if let formula = attrs[.formulaSource] as? String {
          // Two adjacent identical formulas may be merged into one attribute run.
          value.replaceCharacters(in: local, with: String(repeating: formula, count: part.length))
        }
      }
      return value as String
    }
    guard let store = textStorage, range.length > 0,
      let style = store.attribute(.paragraphStyle, at: range.location, effectiveRange: nil)
        as? NSParagraphStyle
    else { return original(range) }
    if tabularRows > 0 && store.attribute(.alignmentTab, at: 0, effectiveRange: nil) != nil {
      // The leading tab aligns the first column. Never remove a real
      // empty field, or a field separator at the start of a partial selection.
      let text = original(range)
      let atStart = range.location == 0 || source.character(at: range.location - 1) == 10
      let body = atStart && text.hasPrefix("\t") ? String(text.dropFirst()) : text
      return body.replacingOccurrences(of: "\n\t", with: "\n")
    }
    guard style.textBlocks.first is NSTextTableBlock else { return original(range) }
    var result = ""
    var previous: Int?
    store.enumerateAttribute(.paragraphStyle, in: range) { value, span, _ in
      guard let block = (value as? NSParagraphStyle)?.textBlocks.first as? NSTextTableBlock
      else { return }
      if let previous { result += previous == block.startingRow ? "\t" : "\n" }
      previous = block.startingRow
      let raw = original(span)
      result += raw.hasSuffix("\n") ? String(raw.dropLast()) : raw
    }
    return result
  }

  @objc func quoteSelection() {
    let range = selectedRange()
    guard !isHiddenOrHasHiddenAncestor, range.length > 0 || drag?.extended == true, range.location != NSNotFound,
      NSMaxRange(range) <= (string as NSString).length, let chat = activeContainer?.scroll?.chat,
      chat.acceptsComposerInput
    else { return }
    let text = drag?.text() ?? quotedText(in: range)
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    clearReplySelection()
    MessageTools.insertInDraft(Line(kind: .agent, text: text), quoted: true, chat: chat, window: window)
  }
}

private extension NSAttributedString {
  func hasSamePrefix(_ previous: NSAttributedString) -> Bool {
    if self === previous { return true }
    // Attributed equality can equate different Unicode spellings. Keep
    // exact text and UTF-16 offsets together on both replay and append.
    guard length >= previous.length, SourceText.starts(string, with: previous.string) else { return false }
    if length == previous.length { return previous.isEqual(to: self) }
    // Avoid copying a long prefix just to compare its few styles. Markdown
    // can split an existing run, so walk to the earlier of the two ends.
    // Leave heavily styled prefixes to Foundation.
    if previous.length >= 1024 {
      var start = 0
      for _ in 0..<min(64, previous.length / 64) {
        var left = NSRange(), right = NSRange()
        let old = previous.attributes(at: start, effectiveRange: &left)
        let current = attributes(at: start, effectiveRange: &right)
        guard old.count == current.count, old.allSatisfy({ key, value in
          guard let other = current[key] else { return false }
          return (value as? NSObject)?.isEqual(other) == true
        }) else { return false }
        start = min(NSMaxRange(left), NSMaxRange(right))
        if start >= previous.length { return true }
      }
      // For a small append to a densely styled paragraph, compare the
      // projected result of applying just the delta to a private copy.
      // A combining scalar may extend the last character of the prefix.
      let added = length - previous.length
      if added <= 1024 {
        let candidate = NSMutableAttributedString(attributedString: previous)
        candidate.append(attributedSubstring(from: NSRange(location: previous.length, length: added)))
        return candidate.isEqual(to: self)
      }
    }
    return previous.isEqual(to: attributedSubstring(from: NSRange(location: 0, length: previous.length)))
  }
  // Report an actual append so the ink pass can reuse the prefix check.
  @discardableResult
  func apply(to storage: NSTextStorage, appendingTo previous: NSAttributedString?, prose: Bool = true) -> Bool {
    let offset = storage.length
    // Markdown can restyle existing characters when a delimiter closes.
    storage.beginEditing()
    defer { storage.endEditing() }
    // Keep typography out of the immutable source comparison. When the
    // new suffix starts a new grapheme only its left seam needs revisiting.
    if let previous, previous.length == offset, offset > 0, offset < length, hasSamePrefix(previous) {
      let seam = (string as NSString).rangeOfComposedCharacterSequence(at: offset).location
      if seam == offset {
        storage.append(attributedSubstring(from: NSRange(location: offset, length: length - offset)))
        if prose { MixedScriptSpacing.apply(to: storage, from: offset) }
      } else {
        // A combining mark can turn the last digit into an emoji. Restore
        // the predecessor's original advance as well as the joined cluster.
        let start = seam == 0 ? 0 : (string as NSString).rangeOfComposedCharacterSequence(at: seam - 1).location
        storage.replaceCharacters(in: NSRange(location: start, length: offset - start),
          with: attributedSubstring(from: NSRange(location: start, length: length - start)))
        if prose { MixedScriptSpacing.apply(to: storage, from: start) }
      }
      return true
    }
    storage.setAttributedString(self)
    if prose { MixedScriptSpacing.apply(to: storage) }
    return false
  }
}

// A single-use head start for a long paragraph in history or the streaming tail.
// This object belongs to one feed, item and column width. It never waits for a
// worker on the display path, even if the user jumps during preparation.
@MainActor final class ParagraphBuffer {
  nonisolated static let minimum = 3072
  private final class Document {
    let storage = NSTextStorage()
    let container: NSTextContainer
    private let manager = NSLayoutManager()
    private(set) var source = NSAttributedString(string: "")

    let style: ReadingStyle
    init(width: CGFloat, style: ReadingStyle) {
      self.style = style
      manager.backgroundLayoutEnabled = false
      container = NSTextContainer(containerSize: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
      container.widthTracksTextView = false
      container.heightTracksTextView = false
      container.lineFragmentPadding = 0
      storage.addLayoutManager(manager)
      manager.addTextContainer(container)
    }

    // The first color glyph on a CPU-backed text surface may lazily load
    // the emoji font's bitmap data. Rasterize one short sample while the
    // reader is away. Never wait for this work on the main thread.
    private static let warm = OSAllocatedUnfairLock(initialState: false)
    private func prepareColorGlyphs(_ line: String) {
      guard !Task.isCancelled, !Self.warm.withLock({ $0 }) else { return }
      let suffix = String(line.suffix(48))
      guard suffix.unicodeScalars.contains(where: { $0.properties.isEmojiPresentation }),
        Self.warm.withLock({ done in
          if done { return false }
          done = true
          return true
        }), let color = CGColorSpace(name: CGColorSpace.sRGB),
        let ctx = CGContext(data: nil, width: 1024, height: 48, bitsPerComponent: 8,
          bytesPerRow: 0, space: color, bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.premultipliedFirst.rawValue) else { return }
      ctx.textPosition = CGPoint(x: 0, y: 14)
      CTLineDraw(CTLineCreateWithAttributedString(ReplyTypography.plain(suffix, style: style)), ctx)
    }

    func update(_ line: String) {
      let next = ReplyTypography.plain(line, style: style, width: container.containerSize.width)
      next.apply(to: storage, appendingTo: source)
      source = next
      if !Task.isCancelled {
        manager.ensureLayout(for: container)
        prepareColorGlyphs(line)
      }
    }
  }

  let item: String
  private var offeredBytes = 0
  nonisolated private static let limit = 96 * 1024
  private var checkedBytes = 0
  private var paragraphBytes = 0
  #if STREAM_TEST
    private(set) var offers = 0
    var pendingOffer: Bool { trailing != nil }
  #endif
  private var pending: (text: String, deadline: ContinuousClock.Instant)?
  private var trailing: Task<Void, Never>?
  private let input: AsyncStream<String>.Continuation
  private let worker: Task<Void, Never>
  // Only swap ownership under the lock. Neither TextKit layout nor view
  // creation runs under it. The worker never touches a document after take().
  private let slot = OSAllocatedUnfairLock(uncheckedState: Optional<Document>.none)
  #if MARKDOWN_TEST || STREAM_TEST || SCROLL_TEST
    var preparedLength: Int { slot.withLockUnchecked { $0?.source.length ?? 0 } }
  #endif

  #if SCROLL_TEST
    fileprivate func waitForHistoryLayout() async { await worker.value }
  #endif
  fileprivate var isPrepared: Bool { slot.withLockUnchecked { $0 != nil } }

  init(item: String, width: CGFloat, settled: String? = nil) {
    self.item = item
    let history = settled != nil
    let minimum = history ? ParagraphPrefetch.minimum : Self.minimum
    let (stream, input) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
    self.input = input
    let style = ReadingPreferences.shared.style
    worker = Task.detached(priority: .utility) { [slot] in
      var spare: Document?
      for await text in stream {
        guard !Task.isCancelled else { return }
        let limit = Self.limit
        let bytes = text.utf8.suffix(limit + 1)
        let start = bytes.lastIndex(of: 10).map { bytes.index(after: $0) } ?? bytes.startIndex
        guard (minimum...limit).contains(bytes[start...].count) else { continue }
        let line = start == text.startIndex ? text : String(text[start...])
        guard !ReplyTypography.needsInlineParsing(line) else { continue }
        if history {
          // Only a single prose block takes the full column. Verify the
          // block on the worker, including indented quotes and ordered lists.
          guard start == text.startIndex, !line.utf8.contains(13),
            ReplyMarkdown.heading(line) == nil,
            case .line(let parsed) = ReplyMarkdown.parse(line).first,
            SourceText.identical(parsed, text) else { continue }
        }
        // Two independent text networks. Keep the last completed prefix
        // available while extending the other one. No views on this worker.
        if spare == nil { spare = Document(width: width, style: style) }
        spare?.update(line)
        slot.withLockUnchecked { ready in
          if !Task.isCancelled { swap(&ready, &spare) }
        }
      }
    }
    if let settled {
      input.yield(settled)
      input.finish()
    }
  }
  deinit { trailing?.cancel(); worker.cancel(); input.finish() }
  func prepare(_ text: String) {
    let bytes = text.utf8.count
    guard !worker.isCancelled, bytes >= Self.minimum, bytes > checkedBytes else { return }
    // FeedScroll verifies the append range and discards this buffer on a
    // correction. Only scan the added bytes, even when an oversized line
    // spans many frames. A new LF can make its tail useful.
    let added = min(bytes - checkedBytes, Self.limit + 1)
    checkedBytes = bytes
    let grown = min(Self.limit + 1, paragraphBytes + added)
    paragraphBytes = text.utf8.withContiguousStorageIfAvailable { buffer in
      let start = buffer.count - added
      guard let base = buffer.baseAddress, memchr(base + start, 10, added) != nil,
        let lf = buffer[start...].lastIndex(of: 10) else { return grown }
      return buffer.count - lf - 1
    } ?? {
      let suffix = text.utf8.suffix(added)
      guard let lf = suffix.lastIndex(of: 10) else { return grown }
      return suffix.distance(from: lf, to: suffix.endIndex) - 1
    }()
    guard (Self.minimum...Self.limit).contains(paragraphBytes) else {
      // Keep the last useful document for a partial handoff.
      cancelPending()
      return
    }
    if bytes - offeredBytes >= 1024 {
      cancelPending()
      offer(text)
      return
    }
    // A tool or server pause can leave a short suffix below the next
    // batch boundary. Prepare it while the reader is still in history.
    // Small deltas move one deadline. Keep only the newest text and avoid
    // creating and cancelling a sleeping task for every display interval.
    pending = (text, .now.advanced(by: .milliseconds(120)))
    guard trailing == nil else { return }
    trailing = Task { [weak self] in
      while let due = self?.pending?.deadline {
        do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
        guard !Task.isCancelled, let self, let latest = self.pending else { return }
        if latest.deadline > .now { continue }
        self.trailing = nil
        self.pending = nil
        self.offer(latest.text)
        return
      }
    }
  }
  private func offer(_ text: String) {
    offeredBytes = text.utf8.count
    #if STREAM_TEST
      offers += 1
    #endif
    input.yield(text)
  }
  private func cancelPending() {
    trailing?.cancel()
    trailing = nil
    pending = nil
  }
  func stop() {
    cancelPending()
    worker.cancel()
    input.finish()
  }
  func cancel() {
    stop()
    slot.withLockUnchecked { $0 = nil }
  }
  func take(_ value: NSAttributedString, coordinator: SelectableRun.Coordinator) -> SelectionView? {
    #if SCROLL_TEST
      let start = ScrollProbe.now()
    #endif
    let document = slot.withLockUnchecked { ready in
      defer { ready = nil }
      return ready
    }
    stop()
    guard let doc = document, doc.storage.length == doc.source.length,
      value.hasSamePrefix(doc.source) else { return nil }
    // Finish a partial hit before attaching the view. updateNSView can then
    // use identity for both full and partial hits, avoiding a second prefix
    // check and text view invalidation while the row is being mounted.
    let offset = doc.source.length
    if offset < value.length {
      value.apply(to: doc.storage, appendingTo: doc.source)
    }
    let view = SelectionView(frame: .zero, textContainer: doc.container)
    view.preparedStorage = doc.storage
    coordinator.source = value
    #if SCROLL_TEST
      view.preparedLength = offset
      view.handoffMS = ScrollProbe.ms(start)
    #endif
    return view
  }
}

// Keep only the next few settled paragraphs in scroll order. A change of
// direction drops the old workers. Their slots are private, so late results
// cannot replace a newer document. No hosting views live in this cache.
@MainActor final class ParagraphPrefetch {
  fileprivate static let minimum = 768
  private struct Entry {
    let text: String
    let width: CGFloat
    let style: ReadingStyle
    let buffer: ParagraphBuffer

    func matches(_ id: String, _ source: String, _ column: CGFloat, _ reading: ReadingStyle) -> Bool {
      width == column && style == reading && SourceText.identical(buffer.item, id)
        && SourceText.identical(text, source)
    }
  }
  private var entries = [String: Entry]()
  #if SCROLL_TEST
    var count: Int { entries.count }
    func waitForHistoryLayouts() async {
      for entry in entries.values { await entry.buffer.waitForHistoryLayout() }
    }
    var preparedCount: Int { entries.values.filter { $0.buffer.isPrepared }.count }
  #endif

  func prepare(_ candidates: [(id: String, text: String)], width: CGFloat) {
    let style = ReadingPreferences.shared.style
    var next = [String: Entry]()
    var remaining = 48 * 1024
    for (id, text) in candidates.prefix(5) {
      let bytes = text.utf8.count
      guard (Self.minimum...32768).contains(bytes), bytes <= remaining else { continue }
      if let entry = entries[id], entry.matches(id, text, width, style) {
        next[id] = entry
      } else {
        next[id] = Entry(text: text, width: width, style: style,
          buffer: ParagraphBuffer(item: id, width: width, settled: text))
      }
      remaining -= bytes
    }
    entries = next
  }

  func take(_ id: String, text: String, width: CGFloat, style: ReadingStyle) -> ParagraphBuffer? {
    guard let entry = entries.removeValue(forKey: id),
      entry.matches(id, text, width, style), entry.buffer.isPrepared else { return nil }
    return entry.buffer
  }

  func reset() { entries.removeAll() }
}

// Preserve a single text storage, layout manager and selection across a tall
// reply, without asking CA to allocate a backing surface for the full height.
// Offset the native text container by the start of the backing view.
// AppKit still handles selection, hit testing and accessibility.
private final class ParagraphViewport: NSView {
  let text: SelectionView
  private weak var clip: NSClipView?
  override var isFlipped: Bool { true }

  init(_ text: SelectionView) {
    self.text = text
    super.init(frame: .zero)
    clipsToBounds = true
    addSubview(text)
    text.wantsLayer = true
    if text.preparedStorage != nil { text.layerContentsRedrawPolicy = .onSetNeedsDisplay }
  }
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: clip)
    clip = window == nil ? nil : enclosingScrollView?.contentView
    needsLayout = true
    if let clip {
      clip.postsBoundsChangedNotifications = true
      NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
        name: NSView.boundsDidChangeNotification, object: clip)
    }
  }
  override func viewDidUnhide() {
    super.viewDidUnhide()
    needsLayout = true
  }
  @objc private func scrolled(_ note: Notification) { updateRegion() }
  override func layout() {
    super.layout()
    updateRegion()
  }
  override func viewWillDraw() {
    updateRegion()
    super.viewWillDraw()
  }

  private func updateRegion() {
    guard window != nil, !isHiddenOrHasHiddenAncestor, bounds.width > 0, bounds.height > 0,
      clip == nil || (clip?.bounds.height ?? 0) > 0 else { return }
    var region = bounds
    let step: CGFloat = 64
    let inset = step / 2
    let allowance = step * 3
    if let clip, bounds.height > clip.bounds.height + allowance, clip.bounds.height > 0 {
      let visible = convert(clip.bounds, from: clip).intersection(bounds)
      guard !visible.isEmpty else { return }
      let current = text.frame
      // Well inside a long paragraph, leave more room in the direction
      // that ran out of backing. Returning to the tail stays compact.
      let interior = visible.minY > step && visible.maxY < bounds.maxY - step
      let extra: CGFloat = interior ? 160 : 0
      // Keep the existing pixels across scroll events covered by either
      // margin. A small snapped margin lets the tail grow several lines
      // before another bitmap is needed.
      if current.width == bounds.width, current.height <= ceil(clip.bounds.height) + allowance + extra,
        current.minY <= visible.minY, current.maxY >= visible.maxY { return }
      let movedUp = visible.minY < current.minY
      let before = inset + (movedUp ? extra : 0)
      let after = inset + (movedUp ? 0 : extra)
      let top = max(0, floor((visible.minY - before) / step) * step)
      let end = ceil((visible.maxY + after) / step) * step
      region = NSRect(x: 0, y: top, width: bounds.width, height: end - top)
    }
    guard text.frame != region else { return }
    text.frame = region
    text.invalidateTextContainerOrigin()
    text.needsDisplay = true
  }
}

// AppKit replaces selectedTextAttributes with a pale gray when the
// window resigns key. Only sent plain text uses this layout manager.
// Its sole background is the selection. Leave glyphs and ranges to TextKit.
private final class OutgoingLayoutManager: NSLayoutManager {
  static let highlight = NSColor(srgbRed: 0.76, green: 0.89, blue: 1, alpha: 1)
  static let ink = NSColor(srgbRed: 0.015, green: 0.16, blue: 0.38, alpha: 1)

  override func fillBackgroundRectArray(_ rectArray: UnsafePointer<NSRect>, count rectCount: Int,
    forCharacterRange charRange: NSRange, color: NSColor) {
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    Self.highlight.setFill()
    super.fillBackgroundRectArray(rectArray, count: rectCount, forCharacterRange: charRange, color: Self.highlight)
  }
}

struct SelectableRun: NSViewRepresentable {
  let value: NSAttributedString
  var outgoing = false
  var project: String?
  var appending = false
  var ink: Double?
  var buffer: ParagraphBuffer?
  var position: ReplyPosition?
  var tableWidth: CGFloat?
  var tabularRows = 0
  var tableRowStarts = [Int]()
  var streamingTable = false
  // TextKit replaces the requested system font with fallback faces during
  // shaping. Compare immutable inputs, never the resulting text storage.
  @MainActor final class Coordinator {
    var source: NSAttributedString?
    var fading: (range: NSRange, visible: Double)?
    var proseSize: (width: CGFloat, outgoing: Bool, size: CGSize)?
  }
  private var isPlainBody: Bool {
    guard (1...1024).contains(value.length) else { return false }
    var range = NSRange()
    let attributes = value.attributes(at: 0, effectiveRange: &range)
    return range.length == value.length && attributes[.foregroundColor] as? NSColor == .labelColor
      && attributes[.font] as? NSFont == ReadingPreferences.shared.style.font()
      && attributes.keys.allSatisfy { [.font, .foregroundColor, .paragraphStyle, .tracking].contains($0) }
  }
  func makeCoordinator() -> Coordinator { Coordinator() }
  func makeNSView(context: Context) -> NSView {
    let text = Self.makeTextView(buffer?.take(value, coordinator: context.coordinator))
    if outgoing {
      text.textContainer?.replaceLayoutManager(OutgoingLayoutManager())
      text.selectedTextAttributes = [.foregroundColor: OutgoingLayoutManager.ink,
        .backgroundColor: OutgoingLayoutManager.highlight]
    }
    if text.preparedStorage != nil { return ParagraphViewport(text) }
    if !outgoing, tableWidth == nil, position != nil, UserDefaults.standard.bool(forKey: "Tandem.coreTextProse") {
      text.textContainer?.replaceLayoutManager(ProseGlyphLayout())
    }
    return text
  }
  private func textView(_ view: NSView) -> SelectionView {
    if let viewport = view as? ParagraphViewport { return viewport.text }
    return view as! SelectionView
  }
  static func makeTextView(_ prepared: SelectionView? = nil) -> SelectionView {
    let view = prepared ?? SelectionView(frame: .zero)
    view.isEditable = false
    view.isSelectable = true
    view.drawsBackground = false
    view.isHorizontallyResizable = false
    view.isVerticallyResizable = false
    view.textContainerInset = .zero
    view.textContainer?.lineFragmentPadding = 0
    view.textContainer?.widthTracksTextView = false
    view.textContainer?.heightTracksTextView = false
    view.linkTextAttributes = [.foregroundColor: NSColor.linkColor, .cursor: NSCursor.pointingHand]
    view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return view
  }
  func updateNSView(_ host: NSView, context: Context) {
    let view = textView(host)
    view.project = project
    view.openReplyURL = context.environment.openURL
    view.readingPosition = position
    if view.isTable != (tableWidth != nil) { context.coordinator.proseSize = nil }
    view.isTable = tableWidth != nil
    view.streamingTable = streamingTable
    view.tableRowStarts = tableRowStarts
    if view.tabularRows != tabularRows {
      view.tabularRows = tabularRows
      view.textContainerInset = NSSize(width: 0, height: tabularRows > 0 ? SelectionView.headerTop : 0)
      // Keep contiguous layout. TextKit's estimated origins for an unvisited
      // paragraph ignore the tabular row pitch on a jump into deep history.
      view.layoutManager?.backgroundLayoutEnabled = tabularRows == 0
    }
    guard let store = view.textStorage else { return }
    let coordinator = context.coordinator
    let previous = coordinator.source
    let fading = coordinator.fading
    if let fading {
      view.layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: fading.range)
      coordinator.fading = nil
    }
    let unchanged = previous.map { $0.length == value.length && value.hasSamePrefix($0) } ?? false
    let appended: Bool
    if unchanged {
      appended = false
    } else {
      coordinator.source = value
      view.tableSurface = nil
      coordinator.proseSize = nil
      appended = value.apply(to: store, appendingTo: appending ? previous : nil, prose: tableWidth == nil)
    }
    if let prose = view.layoutManager as? ProseGlyphLayout {
      prose.settled = !appending && !outgoing && tableWidth == nil && position != nil && isPlainBody
    }
    guard appending, let ink, let previous, !context.environment.accessibilityReduceMotion,
      appended || (unchanged && fading != nil) else { return }
    // Retargeting a running animation must never darken the previous edge.
    let visible = max(ink, fading?.visible ?? Double(previous.length))
    if let range = StreamLine.fade(view, from: fading?.range.location ?? previous.length, visible: visible) {
      coordinator.fading = (range, visible)
    }
  }
  func sizeThatFits(_ proposal: ProposedViewSize, nsView host: NSView, context: Context)
    -> CGSize?
  {
    let view = textView(host)
    guard let container = view.textContainer, let manager = view.layoutManager else { return nil }
    #if SCROLL_TEST
      let start = view.usedPreparedStorage ? ScrollProbe.now() : nil
      defer { if let start { view.measuredMS += ScrollProbe.ms(start) } }
    #endif
    let proposed = proposal.width ?? 800
    let width: CGFloat = tableWidth ?? max(1, min(proposed, 8_000))
    let size = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
    if container.containerSize != size {
      container.containerSize = size
      context.coordinator.proseSize = nil
    }
    // Temporary ink and selection affect paint only, even after streaming
    // finishes. An outgoing bubble can fit narrower than the proposal.
    if tableWidth == nil, let measured = context.coordinator.proseSize,
      measured.width == width, measured.outgoing == outgoing {
      return measured.size
    }
    if tabularRows > 0 {
      // A fixed row pitch lets measurement and fragment drawing share the
      // same geometry without laying out preceding rows.
      return CGSize(width: width, height: SelectionView.tableHeight(tabularRows))
    }
    manager.ensureLayout(for: container)
    let box = manager.usedRect(for: container)
    // The final cell terminator produces an extra, empty insertion line.
    // It belongs to the editor, outside the table's last row.
    let height = tableWidth != nil && !manager.extraLineFragmentRect.isEmpty
      ? manager.extraLineFragmentRect.minY : box.height
    // A short sent message should hug its text, not occupy the entire column.
    let fitted = outgoing ? min(width, max(1, ceil(box.maxX))) : width
    let result = CGSize(width: fitted, height: max(17, ceil(height)))
    if tableWidth == nil { context.coordinator.proseSize = (width, outgoing, result) }
    return result
  }
}

// Unwrapped code can be indexed without shaping every preceding line.
// Keep UTF-16 offsets for TextKit and recompute just the unsealed tail on append.
@MainActor fileprivate final class CodeRowIndex {
  private(set) var starts = [0]
  private(set) var width: CGFloat = 0
  private var sealedWidth: CGFloat = 0
  private var surface: TextFragmentSurface?
  let pitch: CGFloat
  private let attributes: [NSAttributedString.Key: Any]
  private let advance: CGFloat
  private let han: CGFloat
  private let tabs: [CGFloat]

  init(font: NSFont, pitch: CGFloat, style: NSParagraphStyle) {
    self.pitch = pitch
    attributes = [.font: font, .paragraphStyle: style]
    advance = ("0" as NSString).size(withAttributes: attributes).width
    han = ("中" as NSString).size(withAttributes: attributes).width
    tabs = style.tabStops.map(\.location)
  }

  func update(_ source: NSString) {
    surface = nil
    // CR followed by LF in separate deltas is one terminator.
    var base = starts.last!
    if base > 0, base < source.length, source.character(at: base - 1) == 13, source.character(at: base) == 10 {
      base += 1
      starts[starts.count - 1] = base
    }
    var units = [unichar](repeating: 0, count: source.length - base)
    if !units.isEmpty { source.getCharacters(&units, range: NSRange(location: base, length: units.count)) }
    var shapes = [ArraySlice<unichar>: CGFloat]()
    var i = 0
    repeat {
      let start = i
      var length: CGFloat = 0, complex = false
      while i < units.count {
        let c = units[i]
        if c == 10 || c == 13 || c == 0x2028 || c == 0x2029 { break }
        switch c {
        case 32...126: length += advance
        case 0x4e00...0x9fff: length += han
        case 9: if let next = tabs.first(where: { $0 > length }) { length = next }
        default: complex = true
        }
        i += 1
      }
      // Ask AppKit for complex shaping only, and reuse repeated lines within
      // this update without retaining a second copy of the source.
      if complex {
        let key = units[start..<i]
        if let cached = shapes[key] {
          length = cached
        } else {
          let text = source.substring(with: NSRange(location: base + start, length: i - start)) as NSString
          length = text.size(withAttributes: attributes).width
          if shapes.count < 256 { shapes[key] = length }
        }
      }
      width = max(sealedWidth, length)
      if i == units.count { break }
      sealedWidth = width
      if units[i] == 13 && i + 1 < units.count && units[i + 1] == 10 { i += 1 }
      i += 1
      starts.append(base + i)
    } while i < units.count
  }

  func draw(_ view: SelectionView, dirty: NSRect) {
    let area = dirty.intersection(view.bounds)
    guard !area.isEmpty, let storage = view.textStorage, let container = view.textContainer else { return }
    var origin = view.textContainerOrigin
    let first = max(0, Int(floor((area.minY - origin.y) / pitch)) - 1) / 8 * 8
    let end = min(starts.count, (Int(ceil((area.maxY - origin.y) / pitch)) + 8) / 8 * 8)
    guard first < end else { return }
    let stop = end == starts.count ? storage.length : starts[end]
    guard stop > starts[first], stop <= storage.length else { return }
    origin.y += CGFloat(first) * pitch
    if surface == nil { surface = TextFragmentSurface() }
    surface?.draw(storage: storage, range: NSRange(location: starts[first], length: stop - starts[first]),
      origin: origin, width: container.containerSize.width, source: view.layoutManager)
  }
}

// Keep one TextKit document while an open fence grows and while a long
// completed block is highlighted. Text selection stays in the same view.
struct CodeDocument: NSViewRepresentable {
  @Environment(\.feedPriority) private var priority
  let text: String
  let closed: Bool
  var showNumbers = false
  var position: ReplyPosition?

  @MainActor final class Coordinator {
    var snapshot = ""
    var highlight: Task<Void, Never>?
    var measured: CGSize?
    private var prepared = false
    var sealedWidth: CGFloat = 0
    var lastLine = 0
    private var sealedLines = 0
    private var numbered = false

    func update(_ text: String, closed: Bool, view: SelectionView, showNumbers: Bool = false,
      priority: ScrollPriority? = nil) {
      if numbered != showNumbers {
        numbered = showNumbers
        measured = nil
        lastLine = 0
        sealedWidth = 0
      }
      guard let storage = view.textStorage, let manager = view.layoutManager else { return }
      let oldCount = snapshot.utf8.count
      let bytes = text.utf8
      // Replayed items and corrections can have the same ID. Compare actual
      // bytes so a canonically equivalent spelling can't shift UTF-16 ranges.
      let samePrefix = SourceText.starts(text, with: snapshot)
      let changed = !samePrefix || bytes.count != oldCount
      if prepared && closed && !changed { return }
      // Short blocks loaded from history can use already prepared attributes.
      // Never replace a live document just because its closing fence arrived.
      if (snapshot.isEmpty || prepared) && closed && !text.isEmpty && bytes.count < 1200,
        priority?.deferring != true {
        let value = ReplyTypography.code(text, RichReply.highlight(text))
        if SourceText.identical(value.string, text) {
          storage.setAttributedString(value)
          snapshot = text
          measured = nil
          lastLine = 0
          sealedWidth = 0
          prepared = true
          return
        }
      }
      let appending = samePrefix && !prepared
      if (changed || !closed), let highlight {
        highlight.cancel()
        self.highlight = nil
        manager.removeTemporaryAttribute(.foregroundColor, forCharacterRange:
          NSRange(location: 0, length: storage.length))
      }
      if changed || prepared {
        prepared = false
        let suffix = appending ? String(decoding: bytes.dropFirst(oldCount), as: UTF8.self) : text
        let style = NSMutableParagraphStyle()
        let font = ReadingPreferences.shared.style.mono()
        let gap = ReadingPreferences.shared.style.codeGap
        if bytes.count >= 8192 && (view.codeRows != nil || bytes.contains(10)) {
          let pitch = ceil(manager.defaultLineHeight(for: font)) + gap
          style.minimumLineHeight = pitch
          style.maximumLineHeight = pitch
          if !appending || view.codeRows == nil {
            view.codeRows = CodeRowIndex(font: font, pitch: pitch, style: style)
            // Discard variable-height origins when a live fence first
            // crosses the threshold into fixed-pitch drawing.
            view.codeLineStarts.removeAll(keepingCapacity: true)
            manager.backgroundLayoutEnabled = false
            if appending && storage.length > 0 {
              storage.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: storage.length))
            }
          }
        } else {
          style.lineSpacing = gap
          if view.codeRows != nil {
            view.codeRows = nil
            manager.backgroundLayoutEnabled = true
          }
        }
        let fragment = NSAttributedString(string: suffix, attributes: [
          .font: font,
          .foregroundColor: NSColor.labelColor, .paragraphStyle: style])
        if appending {
          storage.append(fragment)
        } else {
          storage.setAttributedString(fragment)
          sealedWidth = 0
          lastLine = 0
        }
        if let rows = view.codeRows {
          rows.update(storage.mutableString)
          if let container = view.textContainer, rows.width >= container.containerSize.width {
            // Keep an exceptionally wide line unwrapped even beyond the
            // default two-million-point text container.
            container.containerSize.width = ceil(rows.width) + 2
          }
        }
        measured = nil
        snapshot = text
      }
      guard closed, !text.isEmpty, highlight == nil, bytes.count < 60_000 else { return }
      // Syntax changes color only. Replacing the entire storage here also
      // invalidates geometry and the user's selection at the end of a reply.
      highlight = Task { [weak manager, weak view] in
        do { try await priority?.waitForIdle() } catch { return }
        guard !Task.isCancelled, manager != nil else { return }
        let scan = Task.detached(priority: .utility) { RichReply.tokens(text) }
        let tokens = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
        do { try await priority?.waitForIdle() } catch { return }
        guard !Task.isCancelled, let manager else { return }
        var began = CACurrentMediaTime()
        for token in tokens {
          manager.addTemporaryAttribute(.foregroundColor, value: token.color,
            forCharacterRange: token.range)
          if CACurrentMediaTime() - began > 0.0015 {
            await Task.yield()
            do { try await priority?.waitForIdle() } catch { return }
            guard !Task.isCancelled else { return }
            began = CACurrentMediaTime()
          }
        }
        if view?.codeRows != nil { view?.needsDisplay = true }
      }
    }

    func size(in view: SelectionView) -> CGSize? {
      if let measured { return measured }
      guard let container = view.textContainer, let manager = view.layoutManager else { return nil }
      if let rows = view.codeRows {
        let count = numbered ? rows.starts.count : 0
        if view.codeLineStarts.count > count { view.codeLineStarts.removeSubrange(count...) }
        for row in view.codeLineStarts.count..<count {
          view.codeLineStarts.append(CGFloat(row) * rows.pitch)
        }
        return measure(view, width: rows.width, height: CGFloat(rows.starts.count) * rows.pitch)
      }
      manager.ensureLayout(for: container)
      let end = manager.numberOfGlyphs
      // After appending a newline, usedRect can span the full unwrapped
      // container. Measure the actual line fragments, revisiting the last
      // unsealed line in case a new character changes its shaping.
      if lastLine > end {
        lastLine = 0
        sealedWidth = 0
      }
      var width = sealedWidth
      // The previous last fragment may have grown. Keep only sealed origins,
      // just as we do for width, rather than laying out a second text column.
      if lastLine == 0 { sealedLines = 0 }
      view.codeLineStarts.removeSubrange(sealedLines...)
      let range = NSRange(location: lastLine, length: end - lastLine)
      manager.enumerateLineFragments(forGlyphRange: range) { rect, used, _, glyphs, _ in
        width = max(width, used.maxX)
        if self.numbered { view.codeLineStarts.append(rect.minY) }
        if NSMaxRange(glyphs) < end {
          self.lastLine = NSMaxRange(glyphs)
          self.sealedWidth = width
          self.sealedLines = view.codeLineStarts.count
        }
      }
      if numbered, snapshot.last?.isNewline == true, manager.extraLineFragmentTextContainer === container {
        view.codeLineStarts.append(manager.extraLineFragmentRect.minY)
      }
      return measure(view, width: width, height: manager.usedRect(for: container).height)
    }

    private func measure(_ view: SelectionView, width: CGFloat, height: CGFloat) -> CGSize? {
      let count = view.codeLineStarts.count
      view.codeGutter = count < 2 ? 0 :
        ceil((String(count) as NSString).size(withAttributes: SelectionView.numberStyle).width) + 12
      measured = CGSize(width: ceil(width) + 2 + view.codeGutter,
        height: max(17, ceil(height)))
      return measured
    }
  }
  func makeCoordinator() -> Coordinator { Coordinator() }
  func makeNSView(context: Context) -> SelectionView {
    let view = SelectableRun.makeTextView()
    view.isCode = true
    view.textContainer?.containerSize = CGSize(width: 2_000_000, height: CGFloat.greatestFiniteMagnitude)
    return view
  }
  func updateNSView(_ view: SelectionView, context: Context) {
    view.readingPosition = position
    context.coordinator.update(text, closed: closed, view: view, showNumbers: showNumbers, priority: priority)
  }
  func sizeThatFits(_ proposal: ProposedViewSize, nsView view: SelectionView, context: Context)
    -> CGSize? {
    context.coordinator.size(in: view)
  }
  static func dismantleNSView(_ view: SelectionView, coordinator: Coordinator) {
    coordinator.highlight?.cancel()
  }
}

@MainActor enum ReplyTypography {
  private static let cache = RenderMemo<NSAttributedString>(count: 1024, bytes: 4 << 20)
  // Keep the same attachment identity while text continues after a
  // closed formula. Otherwise each token invalidates the paragraph prefix.
  private static let formulas = RenderMemo<NSAttributedString?>(count: 128, bytes: 256 << 10)
  private static let source = RenderMemo<NSAttributedString>(count: 96, bytes: 8 << 20)
  nonisolated private static func paragraph(_ gap: CGFloat) -> NSParagraphStyle {
    let style = NSMutableParagraphStyle()
    style.lineSpacing = gap
    return style
  }
  private static var cachedStyle = ReadingStyle()
  private static var reading: ReadingStyle { ReadingPreferences.shared.style }

  private static func checkStyle() {
    guard cachedStyle != reading else { return }
    cachedStyle = reading
    cache.removeAll()
    tables.removeAll()
    source.removeAll()
  }

  static func plain(_ input: String, width: CGFloat? = nil) -> NSAttributedString {
    plain(input, style: reading, width: width)
  }

  nonisolated static func plain(_ input: String, style: ReadingStyle, width: CGFloat? = nil,
    color: NSColor = .labelColor) -> NSAttributedString {
    var attrs: [NSAttributedString.Key: Any] = [.font: style.font(),
      .foregroundColor: color, .paragraphStyle: paragraph(style.lineGap(for: width))]
    let tracking = style.letterSpacing()
    if tracking != 0 { attrs[.tracking] = tracking }
    return NSAttributedString(string: input, attributes: attrs)
  }
  static func prose(_ input: String, live: Bool = false, width: CGFloat? = nil) -> NSAttributedString {
    if live && !needsInlineParsing(input) { return plain(input, width: width) }
    checkStyle()
    let gap = reading.lineGap(for: width)
    return cache.value("p\(gap)/" + input) { formatted(input, gap: gap) }
  }

  static func heading(_ input: String, size: CGFloat, width: CGFloat? = nil) -> NSAttributedString {
    checkStyle()
    let gap = max(2, (reading.lineGap(for: width) * 0.65).rounded())
    return cache.value("h\(size)/\(gap)/" + input) { formatted(input, gap: gap, heading: size) }
  }

  static func quote(_ input: String, width: CGFloat? = nil) -> NSAttributedString {
    let value = prose(input, width: width)
    guard value.string.contains("\n\n") else { return value }
    // Keep real paragraph breaks for selection and copy. Only compress the
    // empty line in TextKit, leaving wrapped lines and attachments untouched.
    let text = NSMutableAttributedString(attributedString: value)
    let gap = NSMutableParagraphStyle()
    gap.maximumLineHeight = 6
    var afterBreak = false
    for (offset, unit) in value.string.utf16.enumerated() {
      if unit == 10 && afterBreak {
        text.addAttribute(.paragraphStyle, value: gap, range: NSRange(location: offset, length: 1))
      }
      afterBreak = unit == 10
    }
    return text
  }

  private static func formatted(_ input: String, compact: Bool = false,
    gap: CGFloat? = nil, heading: CGFloat? = nil, tableHeader: Bool? = nil) -> NSAttributedString {
    // Protect TeX from the inline Markdown parser. A single placeholder
    // lets emphasis and links span a formula without losing their styling.
    let spans = Formula.spans(input)
    let placeholder = "\u{E000}"
    var markdown = input
    if !spans.isEmpty {
      guard !input.contains(placeholder) else { return plain(input) }
      markdown = ""
      var cursor = input.startIndex
      for span in spans {
        markdown += input[cursor..<span.range.lowerBound]
        markdown += placeholder
        cursor = span.range.upperBound
      }
      markdown += input[cursor...]
    }
    let output = NSMutableAttributedString()
    let parsed = RichReply.parsedInline(markdown)
    let reading = Self.reading
    let style = NSMutableParagraphStyle()
    style.lineSpacing = gap ?? reading.lineGap
    if heading != nil { style.lineBreakStrategy = .pushOut }
    let tracking = reading.letterSpacing(heading: heading)
    var lastLink: URL?
    for run in parsed.runs {
      let token = String(parsed[run.range].characters)
      let kind = run.inlinePresentationIntent ?? []
      let weight: NSFont.Weight = heading != nil || tableHeader == true ? .semibold
        : (kind.contains(.stronglyEmphasized) ? .bold : .regular)
      var font =
        kind.contains(.code)
        ? reading.mono(weight, inline: true)
        : reading.font(weight, at: tableHeader.map(tableSize) ?? heading)
      if kind.contains(.emphasized) {
        font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
      }
      var attrs: [NSAttributedString.Key: Any] = [
        .font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: style,
      ]
      if kind.contains(.code) {
        attrs[MixedScriptSpacing.literal] = true
      } else if tracking != 0 {
        attrs[.tracking] = tracking
      }
      if kind.contains(.strikethrough) {
        attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
      }
      let location = run.link == nil && kind.contains(.code) ? ReplyLink.sourceLocation(token) : nil
      if let link = run.link ?? location {
        attrs[.link] = link
        attrs[.foregroundColor] = NSColor.linkColor
        let hint = ReplyLink.LocalReference(link)?.hint
        let ext = (hint ?? link).pathExtension.lowercased()
        let document = hint.flatMap(ReplyDocument.Format.init)
        if location == nil, link != lastLink,
          document != nil || [
            "swift", "cpp", "h", "hpp", "c", "go", "py", "js", "jsx", "ts", "tsx", "rs", "java",
            "json", "md", "css", "html",
          ].contains(ext)
        {
          let name = ext == "swift" ? "swift" : (document?.icon ?? ReplyDocument.Format.source.icon)
          if let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))?
            .withSymbolConfiguration(.init(paletteColors: [.linkColor]))
          {
            let attach = NSTextAttachment()
            attach.image = symbol
            attach.bounds = NSRect(x: 0, y: -1, width: 14, height: 12)
            let glyph = NSMutableAttributedString(attachment: attach)
            glyph.append(NSAttributedString(string: "\u{2009}"))
            let range = NSRange(location: 0, length: glyph.length)
            glyph.addAttributes(attrs, range: range)
            glyph.addAttribute(.linkDecoration, value: true, range: range)
            output.append(glyph)
          }
        }
      }
      lastLink = run.link
      output.append(NSAttributedString(string: token, attributes: attrs))
    }
    if !spans.isEmpty {
      let raw = output.string as NSString
      // Entities in prose can also decode to the reserved placeholder.
      // If that happens, preserve the input rather than misplacing math.
      guard raw.components(separatedBy: placeholder).count == spans.count + 1 else { return plain(input) }
      var search = NSRange(location: 0, length: raw.length)
      for span in spans.reversed() {
        let hit = raw.range(of: placeholder, options: .backwards, range: search)
        guard hit.location != NSNotFound else { return plain(input) }
        let original = String(input[span.range])
        let rendered = span.closed ? formulas.value(compact ? "compact" + original : original) {
          Formula.typeset(original, span: span, compact: compact)
        } : nil
        if let rendered {
          let attributes = output.attributes(at: hit.location, effectiveRange: nil)
          output.replaceCharacters(in: hit, with: rendered)
          output.addAttributes(attributes, range: hit)
        } else {
          output.replaceCharacters(in: hit, with: original)
        }
        search.length = hit.location
      }
    }
    return output
  }
  struct Table {
    let width: CGFloat
    let text: NSAttributedString
    var tabularRows = 0
    var rowStarts = [Int]()
  }
  private static let tables = RenderMemo<Table>(count: 48, bytes: 2 << 20)

  // Each live table owns just its latest snapshot. Never put successive
  // versions of a growing document in the history cache.
  @MainActor final class TableBuffer {
    fileprivate var rows = [[String]]()
    fileprivate var alignment = [NSTextAlignment]()
    fileprivate var style = ReadingStyle()
    fileprivate var available: CGFloat?
    fileprivate var last: Table?
    fileprivate var tailStart = 0
    fileprivate var widths = [CGFloat]()
    fileprivate var beforeTail = [CGFloat]()
    fileprivate var cells = [[(text: NSAttributedString, width: CGFloat)]]()
    fileprivate var grid: NSTextTable?
    #if MARKDOWN_TEST
      fileprivate(set) var measurements = 0
    #endif

    // The last row may still be changing. A correction further back,
    // a font change or crossing the block/tab threshold starts a new layout.
    fileprivate func prefix(_ next: [[String]], _ columns: [NSTextAlignment]) -> Int {
      guard let last, style == reading, alignment == columns, next.count >= rows.count,
        (last.tabularRows > 0) == (next.count * columns.count > 128)
      else { return 0 }
      for r in rows.indices where !rows[r].elementsEqual(next[r], by: SourceText.identical) {
        return r == rows.count - 1 ? r : 0
      }
      return rows.count
    }

    fileprivate func prefixLength(_ count: Int) -> Int {
      count == rows.count ? last?.text.length ?? 0 : tailStart
    }
  }

  // Reserve room for the next few characters. Fixed-pitch rows must always
  // fit their text. The settled document returns to its exact natural widths.
  private static func liveWidth(_ width: CGFloat) -> CGFloat {
    100 + ceil((width - 100) / 32) * 32
  }

  static func table(_ rows: [[String]], _ columns: [ReplyMarkdown.Column], streaming: Bool = false,
    buffer: TableBuffer? = nil, width: CGFloat? = nil) -> Table {
    let available = width.flatMap { $0.isFinite && $0 >= 1 ? floor($0) : nil }
    checkStyle()
    let alignment: [NSTextAlignment] = columns.map {
      switch $0 {
      case .leading: .left
      case .center: .center
      case .trailing: .right
      }
    }
    if streaming {
      let live = buffer ?? TableBuffer()
      let prefix = live.available == available ? live.prefix(rows, alignment) : 0
      live.available = available
      if prefix > 0, prefix == rows.count, let last = live.last { return last }
      let table: Table
      if rows.count * columns.count > 128 {
        live.cells = []
        live.grid = nil
        table = tabbedTable(rows, alignment, available: available, live: live, prefix: prefix)
      } else {
        table = wrappingTable(rows, alignment, available: available, live: live, prefix: prefix)
      }
      live.rows = rows
      live.alignment = alignment
      live.style = reading
      live.last = table
      return table
    }
    // Include alignments and cell boundaries. Count actual cells only
    // when building the cache key, even if most of the table is empty.
    var key = "\(available ?? 0):" + alignment.map { String($0.rawValue) }.joined(separator: ",")
    for row in rows {
      key += "/"
      for cell in row { key += String(cell.utf8.count) + ":" + cell }
    }
    if let hit = tables[key] { return hit }
    if rows.count * columns.count > 128 {
      let table = tabbedTable(rows, alignment, available: available)
      tables[key] = table
      return table
    }
    // A complete, short, plain grid can fit without wrapping. Reuse
    // the fixed-pitch document so measuring a row
    // during a fling doesn't lay out a separate NSTextTableBlock per cell.
    // Keep incomplete tables, inline formatting and empty cells on TextKit's
    // block path. The contents of a streaming cell can still change width.
    if !columns.isEmpty, !rows.isEmpty, rows.allSatisfy({ row in
      row.count == columns.count && row.allSatisfy { cell in
        !cell.isEmpty && cell.utf8.count <= 64 && !needsInlineParsing(cell)
          && cell.rangeOfCharacter(from: separators) == nil
      }
    }) {
      let table = tabbedTable(rows, alignment, available: available)
      if table.width == max(available ?? 0, CGFloat(columns.count) * 100) {
        tables[key] = table
        return table
      }
    }
    let table = wrappingTable(rows, alignment, available: available)
    tables[key] = table
    return table
  }

  private static func tableSize(_ header: Bool) -> CGFloat {
    max(12, reading.size - (header ? 1.5 : 1))
  }
  private static func gutter(_ c: Int, _ count: Int) -> CGFloat { c + 1 < count ? 16 : 0 }

  // Give a description more space than its label. If both columns fit,
  // move the split only as far as needed to avoid an unnecessary line break.
  // Fixed-pitch tab rows cannot wrap, so keep their natural minimum widths.
  private static func fitted(_ measured: [CGFloat], to available: CGFloat?, wrapping: Bool) -> [CGFloat] {
    guard let available, !measured.isEmpty else { return measured }
    let minimum = 100 * CGFloat(measured.count)
    let total = measured.reduce(0, +)
    let target = max(available, wrapping ? minimum : total)
    if measured.count == 2 {
      let split = floor(target * 0.4)
      let first = total <= target ? max(measured[0], min(split, target - measured[1]))
        : min(target - 100, max(100, split))
      return [first, target - first]
    }
    var edge: CGFloat = 0
    var sum: CGFloat = 0
    return measured.indices.map { i in
      sum += measured[i]
      let count = CGFloat(i + 1)
      let next = total <= target
        ? sum + floor((target - total) * count / CGFloat(measured.count))
        : 100 * count + floor((target - minimum) * (sum - 100 * count) / (total - minimum))
      defer { edge = next }
      return next - edge
    }
  }

  private static func wrappingTable(_ rows: [[String]], _ alignment: [NSTextAlignment], available: CGFloat?,
    live: TableBuffer? = nil, prefix: Int = 0) -> Table {
    var widths = Array(repeating: CGFloat(100), count: alignment.count)
    // Only the wrapping path retains individual cells (at most 128).
    let rendered = rows.enumerated().map { r, row in
      row.prefix(alignment.count).enumerated().map { c, source -> (text: NSAttributedString, width: CGFloat) in
        if let live, prefix > 0, r < live.rows.count, c < live.rows[r].count,
          r < prefix || SourceText.identical(source, live.rows[r][c]) {
          return live.cells[r][c]
        }
        #if MARKDOWN_TEST
          live?.measurements += 1
        #endif
        let text = tableCell(source, header: r == 0)
        return (text, ceil(text.size().width) + gutter(c, alignment.count) + 8)
      }
    }
    live?.cells = rendered
    for row in rendered {
      for c in row.indices { widths[c] = max(widths[c], row[c].width) }
    }
    widths = widths.map { min(320, live == nil ? $0 : liveWidth($0)) }
    widths = fitted(widths, to: available, wrapping: true)
    let width = widths.reduce(0, +)
    let text = NSMutableAttributedString()
    let grid: NSTextTable
    var startRow = 0
    if let live, prefix > 0, let last = live.last, let old = live.grid, live.widths == widths {
      grid = old
      startRow = prefix
      text.append(last.text.attributedSubstring(from: NSRange(location: 0, length: live.prefixLength(prefix))))
    } else {
      grid = NSTextTable()
      grid.numberOfColumns = alignment.count
      grid.layoutAlgorithm = .fixed
      grid.setContentWidth(width, type: .absolute)
    }
    live?.grid = grid
    live?.widths = widths
    for r in startRow..<rendered.count {
      if r == rendered.count - 1 { live?.tailStart = text.length }
      let row = rendered[r]
      let font = reading.font(r == 0 ? .semibold : .regular, at: tableSize(r == 0))
      for c in alignment.indices {
        let block = NSTextTableBlock(table: grid, startingRow: r, rowSpan: 1,
          startingColumn: c, columnSpan: 1)
        let margin = gutter(c, alignment.count)
        block.setContentWidth(widths[c] - margin, type: .absolute)
        block.setWidth(margin, type: .absolute, for: .padding, edge: .maxX)
        block.setWidth(r == 0 ? SelectionView.headerTop : reading.tablePadding - 1, type: .absolute, for: .padding, edge: .minY)
        block.setWidth(r == 0 ? SelectionView.headerBottom : reading.tablePadding - 1, type: .absolute, for: .padding, edge: .maxY)
        if r > 0 {
          block.setWidth(0.5, type: .absolute, for: .border, edge: .minY)
          block.setBorderColor(SelectionView.tableRule(r))
        }
        let style = NSMutableParagraphStyle()
        style.lineSpacing = max(2, floor(reading.lineGap / 2))
        style.textBlocks = [block]
        style.alignment = alignment[c]
        let start = text.length
        if c < row.count { text.append(row[c].text) }
        text.append(NSAttributedString(string: "\n", attributes: [.font: font]))
        let range = NSRange(location: start, length: text.length - start)
        text.addAttribute(.paragraphStyle, value: style, range: range)
      }
    }
    return Table(width: width, text: text)
  }
  private static let separators = CharacterSet.newlines.union(CharacterSet(charactersIn: "\t"))
  // A decoded tab or paragraph break is data, not a new table cell.
  // Keep attributes intact, including links on either side of the break.
  private static func tableCell(_ value: String, header: Bool, compact: Bool = false) -> NSAttributedString {
    let parsed = cache.value("t\(header)/\(compact)/" + value) {
      formatted(value, compact: compact, tableHeader: header)
    }
    let cleaned = NSMutableAttributedString(attributedString: parsed)
    MixedScriptSpacing.apply(to: cleaned)
    guard parsed.string.rangeOfCharacter(from: separators) != nil else { return cleaned }
    let source = parsed.string as NSString
    var search = NSRange(location: 0, length: source.length)
    while search.length > 0 {
      let match = source.rangeOfCharacter(from: separators, options: .backwards, range: search)
      guard match.location != NSNotFound else { break }
      cleaned.replaceCharacters(in: match, with: " ")
      search.length = match.location
    }
    return cleaned
  }
  nonisolated static func needsInlineParsing(_ value: String) -> Bool {
    let markers = "$*_`[~<&\\".utf8
    // Test the beginning first, then bounded blocks. An early link or
    // escape should not require scanning a long paragraph for every marker.
    return value.utf8.withContiguousStorageIfAvailable { bytes in
      guard let base = bytes.baseAddress else { return false }
      var start = 0
      while start < bytes.count {
        let n = min(start == 0 ? 256 : 4096, bytes.count - start)
        for token in markers where memchr(base + start, Int32(token), n) != nil { return true }
        start += n
      }
      return false
    } ?? value.utf8.contains { markers.contains($0) }
  }
  // TextKit lays out text blocks eagerly, including empty cells. Larger
  // tables use one paragraph per actual row and share aligned tab stops.
  private static func tabbedTable(_ rows: [[String]], _ alignment: [NSTextAlignment], available: CGFloat?,
    live: TableBuffer? = nil, prefix: Int = 0) -> Table {
    let body = reading.font(at: tableSize(false))
    let header = reading.font(.semibold, at: tableSize(true))
    var widths = Array(repeating: CGFloat(100), count: alignment.count)
    var prefixLength = 0
    var rowStarts = [Int]()
    rowStarts.reserveCapacity(rows.count)
    if let live, prefix > 0 {
      if let last = live.last { rowStarts.append(contentsOf: last.rowStarts.prefix(prefix)) }
      widths = prefix == live.rows.count ? live.widths : live.beforeTail
      prefixLength = live.prefixLength(prefix)
    }
    // Keep the final row separate so closing a Markdown link can discard
    // the width of the unfinished URL without reshaping earlier rows.
    var tail = [(Int, CGFloat)]()
    var tailStart = 0
    func measure(_ c: Int, _ w: CGFloat, last: Bool) {
      #if MARKDOWN_TEST
        live?.measurements += 1
      #endif
      let measured = ceil(w) + gutter(c, alignment.count) + 8
      if live != nil && last { tail.append((c, measured)) }
      else { widths[c] = max(widths[c], measured) }
    }
    let text = NSMutableAttributedString()
    var spans = [(column: Int, range: CFRange)]()
    text.beginEditing()
    for r in prefix..<rows.count {
      let row = rows[r]
      if r == rows.count - 1 { tailStart = text.length }
      let font = r == 0 ? header : body
      var plain = r == 0 ? "" : "\n"
      var offset = text.length + plain.utf16.count
      rowStarts.append(prefixLength + offset)
      func flush() {
        guard !plain.isEmpty else { return }
        let fragment = NSMutableAttributedString(string: plain, attributes: [
          .font: font, .foregroundColor: NSColor.labelColor])
        let tracking = reading.letterSpacing()
        if tracking != 0 {
          fragment.addAttribute(.tracking, value: tracking, range: NSRange(location: 0, length: fragment.length))
        }
        MixedScriptSpacing.apply(to: fragment)
        text.append(fragment)
        plain = ""
      }
      for (c, value) in row.enumerated() {
        if c > 0 || alignment[0] != .left {
          plain += "\t"
          offset += 1
        }
        guard !value.isEmpty else { continue }
        if needsInlineParsing(value) {
          flush()
          let rich = tableCell(value, header: r == 0, compact: true)
          text.append(rich)
          measure(c, rich.size().width, last: r == rows.count - 1)
          offset = text.length
        } else {
          let cell = ReplyMarkdown.singleLineCell(value)
          plain += cell
          let length = cell.utf16.count
          spans.append((c, CFRange(location: offset, length: length)))
          offset += length
        }
      }
      flush()
    }
    // Shape only the new rows, in one typesetter for all plain cells.
    let typesetter = CTTypesetterCreateWithAttributedString(text)
    for (column, range) in spans {
      let line = CTTypesetterCreateLine(typesetter, range)
      let w = CTLineGetTypographicBounds(line, nil, nil, nil)
      measure(column, w, last: range.location >= tailStart)
    }
    if let live {
      live.beforeTail = widths
      for (c, w) in tail { widths[c] = max(widths[c], w) }
      widths = widths.map(liveWidth)
      live.tailStart = prefixLength + tailStart
      if let last = live.last, prefixLength > 0 {
        // Keep existing tab stops and style runs when the new row fits.
        if live.widths == widths, last.tabularRows > 1,
          let style = last.text.attribute(.paragraphStyle, at: last.text.length - 1, effectiveRange: nil) {
          text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
          text.endEditing()
          let result = NSMutableAttributedString(attributedString: last.text)
          result.replaceCharacters(in: NSRange(location: prefixLength, length: result.length - prefixLength), with: text)
          return Table(width: last.width, text: result, tabularRows: rows.count, rowStarts: rowStarts)
        }
        text.insert(last.text.attributedSubstring(from: NSRange(location: 0, length: prefixLength)), at: 0)
      }
      live.widths = widths
    }
    widths = fitted(widths, to: available, wrapping: false)
    let style = NSMutableParagraphStyle()
    style.minimumLineHeight = reading.tableLineHeight + 1
    style.maximumLineHeight = style.minimumLineHeight
    style.paragraphSpacingBefore = SelectionView.rowPadding
    style.paragraphSpacing = SelectionView.rowPadding
    if alignment.first != .left && text.length > 0 {
      text.addAttribute(.alignmentTab, value: true, range: NSRange(location: 0, length: 1))
    }
    var edge: CGFloat = 0
    style.tabStops = widths.indices.compactMap { c in
      defer { edge += widths[c] }
      if c == 0 && alignment[c] == .left { return nil }
      let content = widths[c] - gutter(c, alignment.count)
      let inset: CGFloat = switch alignment[c] {
      case .right: content
      case .center: content / 2
      default: 0
      }
      return NSTextTab(textAlignment: alignment[c], location: edge + inset)
    }
    text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
    if text.length > 0 {
      let heading = style.mutableCopy() as! NSMutableParagraphStyle
      heading.paragraphSpacing = SelectionView.headerBottom
      text.addAttribute(.paragraphStyle, value: heading, range: (text.string as NSString).lineRange(for: NSRange()))
    }
    text.endEditing()
    return Table(width: edge, text: text, tabularRows: rows.count, rowStarts: rowStarts)
  }

  static func code(_ key: String, _ highlighted: @autoclosure () -> AttributedString) -> NSAttributedString {
    checkStyle()
    return source.value(key) {
      let value = highlighted()
      let output = NSMutableAttributedString()
      let font = reading.mono()
      let style = paragraph(reading.codeGap)
      for run in value.runs {
        let text = String(value[run.range].characters)
        let color: NSColor = run.foregroundColor.map { NSColor($0) } ?? .labelColor
        output.append(
          NSAttributedString(
            string: text,
            attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]))
      }
      return output
    }
  }
}
