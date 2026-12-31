import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// A rejected send or supplement prepends its original text to the draft.
// Preserve that prefix across edits only if the remaining source bytes
// still match what the editor last published.
enum DraftRecovery {
  // A failed send may prepend its photos while the user edits the next
  // draft. Match by occurrence, never by image bytes, and leave that
  // recovered prefix untouched. Unrelated replacements invalidate undo.
  static func photoRange(_ range: Range<Int>, expected: [UUID], current: [UUID],
    inserting ids: [UUID], pending: [UUID] = []) -> Range<Int>? {
    guard range.lowerBound >= 0, range.upperBound <= expected.count,
      current.count >= expected.count, !expected.isEmpty || current.isEmpty || current == pending,
      current.suffix(expected.count).elementsEqual(expected),
      ids.isEmpty || Set(current).isDisjoint(with: ids) else { return nil }
    let shift = current.count - expected.count
    return (range.lowerBound + shift)..<(range.upperBound + shift)
  }

  static func prompt(in draft: String, before text: String) -> String? {
    // TextKit hands us UTF-16 snapshots. A prepended prompt necessarily
    // adds code units, so ordinary keystrokes need no UTF-8 conversion.
    guard draft.utf16.count > text.utf16.count else { return nil }
    if text.isEmpty { return draft }
    let suffix = "\n" + text
    guard draft.utf8.count > suffix.utf8.count,
      draft.utf8.suffix(suffix.utf8.count).elementsEqual(suffix.utf8) else { return nil }
    return String(decoding: draft.utf8.dropLast(suffix.utf8.count), as: UTF8.self)
  }

  static func merge(_ value: String, replacing previous: String, in draft: String) -> String? {
    guard let recovered = prompt(in: draft, before: previous) else { return nil }
    return value.isEmpty ? recovered : recovered + "\n" + value
  }
}

// Check the source before asking an image decoder for a full bitmap.
// A highly compressible screenshot may still need hundreds of MiB.
enum DraftPNG {
  static let signature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]
  static let byteLimit = 128 * 1024 * 1024
  static func fits(width: Int, height: Int) -> Bool {
    width > 0 && height > 0 && width <= (64 * 1024 * 1024) / height
  }
  // A screenshot exporter can overwrite a name while an earlier paste
  // is decoding. Follow symbolic links but verify the selected target.
  enum Version: Equatable, Sendable {
    case unavailable
    case file(dev_t, ino_t, off_t, time_t, Int, time_t, Int)

    init(_ info: stat) {
      #if canImport(Darwin)
        let changed = info.st_ctimespec, modified = info.st_mtimespec
      #else
        let changed = info.st_ctim, modified = info.st_mtim
      #endif
      self = .file(info.st_dev, info.st_ino, info.st_size,
        changed.tv_sec, changed.tv_nsec, modified.tv_sec, modified.tv_nsec)
    }
    init(_ url: URL) {
      var info = stat()
      guard url.isFileURL, !url.path.utf8.contains(0),
        fstatat(AT_FDCWD, url.path, &info, 0) == 0,
        info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { self = .unavailable; return }
      self.init(info)
    }
  }
  // Start the metadata read at selection, independently of the per-chat
  // decoder. A discarded drag or cancelled queue drops the remaining work.
  final class Selection: Sendable {
    let urls: [URL]
    #if LEGACY_IMAGE_IMPORT_QUEUE
      init(_ urls: [URL]) { self.urls = urls }
    #else
      private let capture: Task<[Version], Never>
      init(_ urls: [URL]) {
        self.urls = urls
        capture = Task.detached(priority: .userInitiated) {
          var versions = [Version]()
          for url in urls {
            guard !Task.isCancelled else { return [] }
            versions.append(Version(url))
          }
          return versions
        }
      }
      deinit { capture.cancel() }
      func versions() async -> [Version] {
        await withTaskCancellationHandler { await capture.value } onCancel: { capture.cancel() }
      }
    #endif
  }
  static func read(_ file: URL, matching selected: Version? = nil) -> Data? {
    guard file.isFileURL, !file.path.utf8.contains(0), selected != .unavailable else { return nil }
    let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    // Use one bounded snapshot for both ImageIO and AppKit, even when
    // Finder supplies a misleading extension or the path is later reused.
    guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
      selected == nil || selected == Version(info), info.st_size > 0, info.st_size <= byteLimit
    else { return nil }
    let before = Version(info)
    guard let data = try? handle.read(upToCount: Int(info.st_size) + 1), data.count == info.st_size,
      fstat(fd, &info) == 0, Version(info) == before else { return nil }
    return data
  }
}

#if canImport(AppKit)
import AppKit
import ImageIO
import UniformTypeIdentifiers

extension DraftPNG {
  enum Input: Sendable {
    case file(URL)
    case clipboard(Data, png: Bool)
  }
  enum Prepared: Sendable {
    case png(Data)
    case other(Data)
  }
  static func prepare(_ input: Input, matching selected: Version? = nil) -> Prepared? {
    autoreleasepool {
      switch input {
      case .file(let url):
        guard let data = read(url, matching: selected) else { return nil }
        return decode(data)
      case .clipboard(let data, let png):
        guard !png || data.starts(with: signature) else { return nil }
        return decode(data)
      }
    }
  }

  private static let formats = Set([UTType.png, .jpeg, .heic, .heif, .tiff].map(\.identifier))
  private static func decode(_ data: Data) -> Prepared? {
    guard !data.isEmpty, data.count <= byteLimit else { return nil }
    // ImageIO can return partial pixels and report success for a truncated stream.
    let png = data.starts(with: signature)
    if png && !data.suffix(12).elementsEqual([0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130]) { return nil }
    guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
      let type = CGImageSourceGetType(source) as String?, formats.contains(type)
    else { return png ? nil : .other(data) }
    guard CGImageSourceGetStatus(source) == .statusComplete,
      let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int,
      fits(width: width, height: height) else { return nil }
    guard CGImageSourceGetCount(source) == 1 else { return .other(data) }
    if type == UTType.jpeg.identifier {
      // Accept trailing padding, but not an end marker belonging only to
      // an embedded preview before the main image's start-of-scan marker.
      guard let end = data.range(of: Data([0xff, 0xd9]), options: .backwards),
        data.range(of: Data([0xff, 0xda]), in: end.upperBound..<data.endIndex) == nil else { return nil }
    }

    let orientation = info[kCGImagePropertyOrientation] as? Int ?? 1
    guard (1...8).contains(orientation) else { return .other(data) }
    let swap = orientation >= 5
    let decoded: CGImage?
    if orientation == 1 {
      let options = [kCGImageSourceShouldCache: true, kCGImageSourceShouldCacheImmediately: true] as CFDictionary
      decoded = CGImageSourceCreateImageAtIndex(source, 0, options)
    } else {
      // Apply rotation and mirroring at full resolution. Never use an
      // embedded preview or leave an orientation tag for the recipient.
      let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: max(width, height),
        kCGImageSourceShouldCacheImmediately: true,
      ]
      decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
    guard let image = decoded, CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
      image.width == (swap ? height : width), image.height == (swap ? width : height),
      let bytes = CFDataCreateMutable(nil, 0),
      let target = CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil)
    else { return nil }
    // Encode pixels with their color space and resolution, never source metadata.
    let x = kCGImagePropertyDPIWidth, y = kCGImagePropertyDPIHeight
    var resolution: [CFString: Any] = [:]
    for (key, from) in [(x, swap ? y : x), (y, swap ? x : y)] {
      if let dpi = info[from] as? Double, dpi.isFinite, dpi > 0 { resolution[key] = dpi }
    }
    CGImageDestinationAddImage(target, image, resolution as CFDictionary)
    guard CGImageDestinationFinalize(target) else { return nil }
    return .png(bytes as Data)
  }
}

extension DraftRecovery {
  static func identical(_ left: String, _ right: String) -> Bool {
    #if (LIVE && !NATIVE_DRAFT_COMPARISON) || (DRAFT_TEST && !WORKSPACE_TEST)
      // Older hosts and standalone composer fixtures lack the workspace helper.
      let lhs = left as NSString, rhs = right as NSString
      return lhs === rhs || (lhs.length == rhs.length && lhs.compare(right, options: .literal) == .orderedSame)
    #else
      return SourceText.identicalDraft(left, right)
    #endif
  }
}

@MainActor struct DraftHeight {
  // Preserve the LF-only layout rule, including CRLF. TextKit snapshots
  // may have no contiguous UTF-8. Never transcode a whole paste to scan it.
  static func hasLineBreak(_ draft: String) -> Bool {
    if let found = draft.utf8.withContiguousStorageIfAvailable({ $0.contains(10) }) { return found }
    let text = draft as NSString
    let capacity = 1024
    return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: capacity) { buffer in
      for start in stride(from: 0, to: text.length, by: capacity) {
        let count = min(capacity, text.length - start)
        text.getCharacters(buffer.baseAddress!, range: NSRange(location: start, length: count))
        if buffer.prefix(count).contains(10) { return true }
      }
      return false
    }
  }

  // ComposerLayout tries the inline width, then the full row if necessary.
  // Keep both answers through sizing and placement. A short draft must
  // match in full, a proven six-line prefix can survive further typing.
  private struct Fit {
    let text: String
    let prefix: Bool
    let width: CGFloat
    let font: NSFont
    let height: CGFloat

    func matches(_ draft: String, width: CGFloat, font: NSFont) -> Bool {
      guard width == self.width, font == self.font else { return false }
      return prefix ? draft.utf16.starts(with: text.utf16) : DraftRecovery.identical(text, draft)
    }
  }
  private var recent: Fit?
  private var alternate: Fit?
  #if DRAFT_TEST
    private(set) var layouts = 0
  #endif

  mutating func measure(_ draft: String, width: CGFloat, font: NSFont) -> CGFloat {
    if let recent, recent.matches(draft, width: width, font: font) { return recent.height }
    if let hit = alternate, hit.matches(draft, width: width, font: font) {
      swap(&recent, &alternate)
      return hit.height
    }
    if recent?.width != width { alternate = recent }
    recent = nil
    let line = NSLayoutManager().defaultLineHeight(for: font)
    let maximum = 6 * line
    func height(_ text: String, limit: CGFloat) -> CGFloat {
      #if DRAFT_TEST
        layouts += 1
      #endif
      return (text as NSString).boundingRect(
        with: NSSize(width: width - 10, height: limit),
        options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font]).height
    }

    // A large paste normally fills all six rows very early. Require a spare
    // row so a word cut at the probe boundary cannot decide the final height.
    // Narrow glyphs, whitespace and zero-width text still get an exact fit.
    let units = draft.utf8.withContiguousStorageIfAvailable { $0.count } ?? draft.utf16.count
    if units > 1024 {
      let probe = draft.prefix(1024)
      if probe.endIndex != draft.endIndex {
        var sample = String(probe)
        if height(sample, limit: 9 * line) >= maximum + line {
          // Reuse only this proven prefix while typing further down. Keep
          // the next scalar to protect the grapheme boundary, and never
          // retain the entire draft or an unbounded combining sequence.
          if sample.utf8.count <= 16_384 {
            sample.unicodeScalars.append(draft.unicodeScalars[probe.endIndex])
            recent = Fit(text: sample, prefix: true, width: width, font: font, height: maximum)
          }
          return maximum
        }
      }
    }
    let text = draft.last?.isNewline == true ? draft + " " : draft
    let result = min(maximum, max(22, ceil(height(text, limit: .greatestFiniteMagnitude)) + 3))
    if units <= 1024 {
      recent = Fit(text: draft, prefix: false, width: width, font: font, height: result)
    }
    return result
  }
}
#endif

#if canImport(AppKit) && !DRAFT_TEST
import Combine
import SwiftUI

#if LIVE
  @testable import TandemCore
#endif

extension Chat {
  // The old editor can remain visible and focused until the next layout.
  // Check selection on new input, never when publishing a queued import.
  var acceptsComposerInput: Bool {
    guard !ended else { return false }
    #if !LEGACY_WORKSPACE && !LEGACY_SUSPENSION
      if let workspace { return workspace.chat === self && !workspace.workspaceSuspended }
    #endif
    return true
  }
}

// Finder can include a generic document icon alongside a file URL. Accept
// a file batch only if *all* items are image files. Other drags keep the
// standard NSTextView behavior, including moving text inside the editor.
@MainActor enum ComposerImages {
  case selection(DraftPNG.Selection)
  static func files(_ urls: [URL]) -> Self { .selection(DraftPNG.Selection(urls)) }
  case clipboard(NSPasteboard, change: Int)

  static let fileOptions: [NSPasteboard.ReadingOptionKey: Any] = [
    .urlReadingFileURLsOnly: true, .urlReadingContentsConformToTypes: [UTType.image.identifier],
  ]
  private static let clipboardIssue = "无法读取剪贴板中的图片，本次未添加图片。"

  private static func report(_ issue: String, to chat: Chat) {
    #if LEGACY_IMAGE_IMPORT_NOTICE
      // Older hosts have only one error field. Leave transport errors alone.
      let warning = "无法读取图片，本次未添加图片。"
      if issue.isEmpty {
        if chat.error == warning { chat.error = "" }
      } else if chat.error.isEmpty { chat.error = warning }
    #else
      if chat.imageImportError != issue { chat.imageImportError = issue }
    #endif
  }

  init?(from board: NSPasteboard) {
    let change = board.changeCount
    if board.types?.contains(.fileURL) == true {
      guard let urls = board.readObjects(forClasses: [NSURL.self], options: Self.fileOptions) as? [URL],
        !urls.isEmpty, urls.count == board.pasteboardItems?.count else { return nil }
      self = .files(urls)
    } else {
      guard board.canReadObject(forClasses: [NSImage.self], options: [:]) else { return nil }
      // A separate text item belongs to NSTextView. A caption or URL
      // supplied alongside an image in the same item is just a fallback.
      if let items = board.pasteboardItems, items.count > 1 {
        let imageTypes = Set(NSImage.readableTypes(for: board))
        if items.contains(where: { $0.types.contains(.string) && imageTypes.isDisjoint(with: $0.types) }) {
          return nil
        }
      }
      self = .clipboard(board, change: change)
    }
  }

  private static func converted(_ image: NSImage?) -> Data? {
    guard let tiff = image?.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
    return bitmap.representation(using: .png, properties: [:])
  }

  // Snapshot pasteboard bytes during paste/drop. Only immutable byte
  // buffers and file locations cross the boundary to the decoder.
  private typealias Input = DraftPNG.Input
  private typealias Prepared = DraftPNG.Prepared
  private func inputs() -> [Input]? {
    switch self {
    case .selection(let files): return files.urls.map(Input.file)
    case .clipboard(let board, let change):
      guard board.changeCount == change, let items = board.pasteboardItems, !items.isEmpty else { return nil }
      // Prefer encoded photos to a TIFF the provider may have to render on demand.
      let types = [UTType.png, .heic, .heif, .jpeg].map { NSPasteboard.PasteboardType($0.identifier) }
        + NSImage.readableTypes(for: board)
      var inputs = [Input]()
      for item in items {
        let available = item.types
        guard let type = types.first(where: available.contains), let data = item.data(forType: type)
        else { return nil }
        inputs.append(.clipboard(data, png: type == .png))
      }
      return board.changeCount == change ? inputs : nil
    }
  }

  // Leave special formats and multi-frame images to AppKit.
  private static func attachment(_ prepared: Prepared?, from input: Input, in chat: Chat) -> Attachment? {
    let png: Data? = autoreleasepool {
      switch prepared {
      case .png(let data): return data
      case .other(let data): return converted(NSImage(data: data))
      case nil: return nil
      }
    }
    if let png { return Attachment(data: png) }
    failed(input, in: chat)
    return nil
  }

  private static func failed(_ input: Input, in chat: Chat) {
    switch input {
    case .file(let url): report("无法读取「\(url.lastPathComponent)」，本次未添加图片。请重新选择。", to: chat)
    case .clipboard: report(clipboardIssue, to: chat)
    }
  }

  private static func publish(_ batch: [Attachment], to chat: Chat, via editor: MessageView?) {
    if let editor, editor.chat === chat {
      editor.appendToDraft("", photos: batch, in: chat)
    } else {
      // The original conversation can still own its draft after the
      // editor has been unmounted or rebound to another conversation.
      chat.photos.append(contentsOf: batch)
    }
  }

  // Accepted batches are staged privately and published as one undo
  // action. A failed item never leaves a partial set in the draft.
  @discardableResult func add(to chat: Chat, via editor: MessageView? = nil) -> Bool {
    guard !chat.ended, editor == nil || editor?.chat === chat else { return false }
    guard let inputs = inputs(), !inputs.isEmpty else {
      Self.report(Self.clipboardIssue, to: chat)
      return false
    }
    #if LEGACY_IMAGE_IMPORT_QUEUE
      var batch = [Attachment]()
      for input in inputs {
        guard let photo = Self.attachment(DraftPNG.prepare(input), from: input, in: chat) else { return false }
        batch.append(photo)
      }
      Self.publish(batch, to: chat, via: editor)
      Self.report("", to: chat)
    #else
      if !chat.importingImages { Self.report("", to: chat) }
      let files: DraftPNG.Selection? = if case .selection(let selection) = self { selection } else { nil }
      chat.enqueueImageImport { [weak chat, weak editor] in
        let versions = await files?.versions()
        guard versions == nil || versions?.count == inputs.count else { return }
        var batch = [Attachment]()
        for (index, input) in inputs.enumerated() {
          guard !Task.isCancelled, chat?.ended == false else { return }
          let selected = versions?[index]
          let prepared: Prepared? = await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
              done.resume(returning: DraftPNG.prepare(input, matching: selected))
            }
          }
          guard !Task.isCancelled, let chat, !chat.ended,
            let photo = Self.attachment(prepared, from: input, in: chat) else { return }
          batch.append(photo)
        }
        guard !Task.isCancelled, let chat, !chat.ended else { return }
        Self.publish(batch, to: chat, via: editor)
      }
    #endif
    return true
  }
}

// Keep command selection local to the mounted composer. Resolve again at
// submission so a stale menu cannot consume a restored draft in another tab.
@MainActor final class SlashCommands: ObservableObject {
  enum Item: Hashable {
    case fast, compact, model, choice(String)
    var title: String {
      switch self {
      case .fast: "/fast"
      case .compact: "/compact"
      case .model: "/model"
      case .choice(let id): id
      }
    }
  }
  private static let roots: [Item] = [.fast, .compact, .model]
  static func matches(_ text: String) -> Bool {
    guard text.first == "/", text.utf8.count < 150, !text.contains(where: \.isNewline) else { return false }
    if text.hasPrefix("/model ") { return true }
    return roots.contains { $0.title.hasPrefix(text) }
  }

  @Published private var dismissed: String?
  @Published private var cursor: Item?
  @Published private var checking = false
  @Published private var failure: String?

  func edited() {
    if dismissed != nil { dismissed = nil }
    if cursor != nil { cursor = nil }
    if failure != nil { failure = nil }
  }

  func items(_ chat: Chat) -> [Item]? {
    let draft = chat.draft
    guard chat.codex, Self.matches(draft), draft != dismissed else { return nil }
    if draft.hasPrefix("/model ") {
      let query = draft.dropFirst(7).trimmingCharacters(in: .whitespaces)
      return chat.choices.filter {
        query.isEmpty || $0.id.localizedCaseInsensitiveContains(query) || $0.name.localizedCaseInsensitiveContains(query)
      }.map { .choice($0.id) }
    }
    return Self.roots.filter { $0.title.hasPrefix(draft) }
  }

  func highlighted(_ items: [Item], draft: String) -> Item? {
    if let cursor, items.contains(cursor) { return cursor }
    // A lone slash must never toggle a paid option by default.
    return draft == "/" ? nil : items.first
  }

  func blocked(_ item: Item, in chat: Chat) -> String? {
    if !chat.photos.isEmpty { return "请先处理草稿中的图片" }
    #if !LEGACY_IMAGE_IMPORT_QUEUE
      if chat.importingImages { return "正在导入图片" }
    #endif
    #if !LEGACY_SESSION_WRITER
      if chat.archiving || chat.requiresAccountConfirmation { return "请先确认会话状态" }
    #endif
    if !chat.ready { return "请先连接 Codex" }
    switch item {
    case .fast:
      #if LEGACY_FAST_MODE
        return "任务结束后重开 Tandem 即可使用"
      #else
        if chat.running && chat.activeTurn.isEmpty { return "请等待当前任务启动" }
        return chat.choice?.supportsFast == true ? nil : "当前模型不支持 Fast"
      #endif
    case .compact:
      #if LEGACY_COMPACTION
        return "请重新打开新版 Tandem 后再压缩"
      #else
        if checking { return "正在确认会话状态…" }
        return ContextCompaction.manualBlock(chat)
      #endif
    case .model, .choice:
      if chat.running { return "请等待当前任务结束" }
      return chat.choices.isEmpty ? "暂无可用模型" : nil
    }
  }

  func detail(_ item: Item, in chat: Chat) -> String {
    if item == .compact, let failure { return failure }
    if let reason = blocked(item, in: chat) { return reason }
    switch item {
    case .fast:
      #if !LEGACY_FAST_MODE
        if chat.fastMode { return "关闭 Fast，恢复标准速度" }
      #endif
      return "开启 Fast，可能消耗更多额度"
    case .compact: return "压缩当前上下文，会消耗额度"
    case .model: return "切换模型"
    case .choice: return ""
    }
  }

  func key(_ event: NSEvent, chat: Chat, editor: MessageView) -> Bool {
    guard event.modifierFlags.isDisjoint(with: [.command, .control, .shift, .option]),
      [53, 125, 126, 48].contains(event.keyCode), let rows = items(chat) else { return false }
    switch event.keyCode {
    case 53:
      dismissed = chat.draft
    case 48:
      if !event.isARepeat { editor.submitVisibleDraft() }
    default:
      guard !rows.isEmpty else { return true }
      let step = event.keyCode == 125 ? 1 : -1
      let index = highlighted(rows, draft: chat.draft).flatMap { rows.firstIndex(of: $0) } ?? (step == 1 ? -1 : 0)
      cursor = rows[(index + step + rows.count) % rows.count]
    }
    return true
  }

  func submit(_ chat: Chat, editor: MessageView) -> Bool {
    guard chat.codex, Self.matches(chat.draft) else { return false }
    if let rows = items(chat), let item = highlighted(rows, draft: chat.draft) {
      choose(item, in: chat, draft: chat.draft, editor: editor)
    } else {
      edited()
    }
    return true
  }

  func choose(_ item: Item, in chat: Chat, draft: String, editor: MessageView) {
    guard editor.chat === chat, chat.acceptsComposerInput, !editor.hasMarkedText(),
      !editor.isHiddenOrHasHiddenAncestor, editor.window?.attachedSheet == nil,
      SourceText.identical(editor.string, draft), SourceText.identical(chat.draft, draft),
      items(chat)?.contains(item) == true, blocked(item, in: chat) == nil else { return }
    edited()
    switch item {
    case .fast:
      #if !LEGACY_FAST_MODE
        guard chat.setFastMode(!chat.fastMode) else { return }
      #else
        return
      #endif
    case .model: break
    case .choice(let id):
      ModelControl(chat: chat).modelBinding(id).wrappedValue = true
      guard chat.selected == id else { return }
    case .compact:
      #if !LEGACY_COMPACTION
        checking = true
        Task { [weak self, weak editor] in
          let reason = await ContextCompaction.manual(chat, draft: draft)
          self?.checking = false
          if editor?.chat === chat, chat.acceptsComposerInput, chat.draft == draft, reason != chat.error {
            self?.failure = reason
          }
        }
      #endif
      return
    }
    chat.draft = item == .model ? "/model " : ""
    editor.syncDraft(chat.draft)
  }
}

// Send buttons and the keyboard must consult the same native editor,
// including a draft restored between SwiftUI updates.
@MainActor final class ComposerSender {
  let commands = SlashCommands()
  let presses = PassthroughSubject<Void, Never>()
  private weak var editor: MessageView?
  func boundEditor(for chat: Chat) -> MessageView? {
    guard let editor, editor.chat === chat, !chat.ended else { return nil }
    return editor
  }
  func removePhoto(_ id: UUID, in chat: Chat) {
    guard !chat.ended else { return }
    if let input = boundEditor(for: chat) { input.removePhoto(id, in: chat) }
    else { chat.photos.removeAll { $0.id == id } }
    resumeTyping(in: chat)
  }
  func bind(_ input: MessageView, firstPhoto: UUID?) {
    editor = input
    input.commands = commands
    input.presses = presses
    if firstPhoto == input.submittedPhoto { input.submittedPhoto = nil }
  }
  func submit(_ chat: Chat) {
    guard let editor, editor.chat === chat, !editor.isHiddenOrHasHiddenAncestor else { return }
    editor.submitVisibleDraft()
  }
  #if !LEGACY_MESSAGE_QUEUE
    func enqueue(_ chat: Chat, after turn: String) {
      guard let editor = boundEditor(for: chat) else { return }
      editor.submitVisibleDraft { chat.enqueueDraft(after: turn) }
      resumeTyping(in: chat)
    }
    func editQueued(_ id: UUID, in chat: Chat) {
      guard chat.acceptsComposerInput, let editor = boundEditor(for: chat),
        !editor.isHiddenOrHasHiddenAncestor, editor.window?.attachedSheet == nil,
        let text = chat.withdrawQueued(id) else { return }
      editor.finishComposition()
      editor.appendToDraft(chat.draft.isEmpty ? text : "\n" + text, photos: [], in: chat)
      resumeTyping(in: chat)
    }
  #endif
  // The click outside the editor commits its marked text and releases
  // focus. Return to that draft only after the preview sheet has closed.
  func resumeTyping(in chat: Chat) {
    DispatchQueue.main.async { [weak editor, weak chat] in
      guard let editor, let chat, chat.acceptsComposerInput, editor.chat === chat, !editor.isHiddenOrHasHiddenAncestor,
        let window = editor.window, window.isKeyWindow, window.attachedSheet == nil,
        !(window.firstResponder is NSTextView) else { return }
      window.makeFirstResponder(editor)
    }
  }
}

final class MessageView: NSTextView {
  fileprivate var draftHeight = DraftHeight()
  weak var commands: SlashCommands?
  weak var chat: Chat?
  var send: (() -> Void)?
  weak var presses: PassthroughSubject<Void, Never>?
  override func mouseDown(with event: NSEvent) {
    pendingPosition = nil
    if event.clickCount == 1, acceptsInput { presses?.send(()) }
    super.mouseDown(with: event)
  }
  private var acceptsInput: Bool {
    chat?.acceptsComposerInput == true && !isHiddenOrHasHiddenAncestor && window?.attachedSheet == nil
  }
  // AppKit's text undo targets the text storage. A detached storage and
  // manager can travel together without keeping the old view hierarchy.
  @MainActor private final class History {
    weak var editor: MessageView?
    let edits = UndoManager()
    init(_ editor: MessageView) {
      self.editor = editor
      for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
        NotificationCenter.default.addObserver(self, selector: #selector(changed),
          name: name, object: edits)
      }
    }
    @objc private func changed() { editor?.historyChanged() }
  }
  private lazy var history = History(self)
  private var edits: UndoManager { history.edits }

  @MainActor private final class Position {
    weak var chat: Chat?
    let ranges: [NSValue]
    let affinity: NSSelectionAffinity
    let offset: CGFloat
    var undo: (History, NSTextStorage)?
    var watch: AnyCancellable?
    init(_ view: MessageView, _ chat: Chat) {
      self.chat = chat
      ranges = view.selectedRanges
      affinity = view.selectionAffinity
      offset = view.pendingPosition?.offset ?? view.enclosingScrollView?.contentView.bounds.minY ?? 0
      // An edit followed by a reset to the very same bytes is a new
      // draft too. Never replay a submitted draft's undo history.
      watch = chat.$draft.removeDuplicates(by: DraftRecovery.identical).dropFirst().sink { [weak self] _ in
        MessageView.saved.removeAll { $0 === self }
      }
    }
  }
  private static var saved = [Position]()
  static func trim(_ ids: Set<UUID>) {
    saved.removeAll { position in
      guard let chat = position.chat else { return true }
      return chat.ended || !ids.contains(chat.id)
    }
  }
  private weak var detached: Chat?
  private var pendingPosition: Position?
  fileprivate var restoringPosition: Bool { pendingPosition != nil }
  fileprivate func cancelRestoration() { pendingPosition = nil }

  // Dismantling the representable may lag behind a same-turn remount.
  // Save at window removal, before AppKit tears down the clip geometry.
  func detachDraft() {
    guard let chat else { return }
    if !chat.ended { finishComposition() }
    else if hasMarkedText() { unmarkText() }
    self.chat = nil
    draftHeight = DraftHeight()
    breakUndoCoalescing()
    Self.saved.removeAll { $0.chat?.ended != false || $0.chat === chat }
    if !chat.ended, !hasMarkedText(), DraftRecovery.identical(chat.draft, string),
      !chat.draft.isEmpty || edits.canUndo || edits.canRedo {
      let position = Position(self, chat)
      if allowsUndo, edits.canUndo || edits.canRedo,
        let storage = textStorage, storage.length <= 512 * 1024, let manager = layoutManager {
        position.undo = (history, storage)
        history.editor = nil
        history = History(self)
        manager.replaceTextStorage(NSTextStorage())
      } else { edits.removeAllActions() }
      Self.saved.append(position)
      // Keep lightweight selections for every live chat. Limit detached
      // TextKit stores and undo stacks to the six most recent evictions.
      if Self.saved.count > 6 { Self.saved[Self.saved.count - 7].undo = nil }
    } else { edits.removeAllActions() }
    pendingPosition = nil
    if !string.isEmpty { string = "" }
    setSelectedRange(NSRange(location: 0, length: 0))
    submittedPhoto = nil
    lastText = ""
  }

  func bindDraft(_ next: Chat) {
    guard chat !== next else { syncDraft(next.draft); return }
    detachDraft()
    detached = nil
    chat = next
    Self.saved.removeAll { $0.chat?.ended != false }
    guard let index = Self.saved.firstIndex(where: { $0.chat === next }) else {
      syncDraft(next.draft)
      return
    }
    let position = Self.saved.remove(at: index)
    position.watch = nil
    if let (prior, storage) = position.undo, let manager = layoutManager,
      DraftRecovery.identical(storage.string, next.draft) {
      history = prior
      history.editor = self
      manager.replaceTextStorage(storage)
    }
    position.undo = nil
    syncDraft(next.draft)
    setSelectedRanges(position.ranges, affinity: position.affinity, stillSelecting: false)
    pendingPosition = position
    DispatchQueue.main.async { [weak self, weak position] in
      guard let self, pendingPosition === position else { return }
      restorePosition()
    }
  }

  // SwiftUI creates the scroll view at zero size. Wait for the clip and
  // the initial first-responder change before restoring its scroll offset.
  fileprivate func restorePosition() {
    guard let position = pendingPosition, let scroll = enclosingScrollView,
      scroll.contentView.bounds.height > 0, scroll.contentView.bounds.width > 0 else { return }
    pendingPosition = nil
    guard let chat, chat === position.chat, !hasMarkedText(), selectedRanges == position.ranges,
      DraftRecovery.identical(chat.draft, lastText) else { return }
    let clip = scroll.contentView
    if let textContainer {
      layoutManager?.ensureLayout(forBoundingRect: NSRect(x: 0, y: position.offset,
        width: clip.bounds.width, height: clip.bounds.height), in: textContainer)
    }
    let y = min(position.offset, max(0, bounds.height - clip.bounds.height))
    clip.scroll(to: NSPoint(x: 0, y: max(0, y)))
    scroll.reflectScrolledClipView(clip)
  }
  // An undo group can restore the backing store without going through the
  // normal typing path. Publish only after the entire group has been applied.
  private func historyChanged() {
    if !DraftRecovery.identical(string, lastText) { publishDraft() }
  }
  // While the IME owns the marked range we cannot replace the NSTextView.
  private var lastText = ""
  private func publishDraft() {
    guard let chat else { return }
    let value = string
    let merged = DraftRecovery.merge(value, replacing: lastText, in: chat.draft)
    lastText = value
    if let merged {
      if !DraftRecovery.identical(chat.draft, merged) { chat.draft = merged }
      // Confirming a candidate can leave the model unchanged. Synchronize
      // once AppKit finishes the edit even if SwiftUI has no work to do.
      if !hasMarkedText() {
        DispatchQueue.main.async { [weak self, weak chat] in
          guard let self, let chat, self.chat === chat else { return }
          self.syncDraft(chat.draft)
        }
      }
    } else if !DraftRecovery.identical(chat.draft, value) { chat.draft = value }
  }
  override var undoManager: UndoManager? { edits }
  // Retain only removed images for the inverse operation. In particular,
  // appending a batch doesn't pin a second copy of the entire photo strip.
  private func replacePhotos(_ range: Range<Int>, with added: [Attachment], in chat: Chat) {
    var next = chat.photos
    let removed = Array(next[range])
    next.replaceSubrange(range, with: added)
    if allowsUndo {
      let expected = next.map(\.id)
      // Undoing the first paste leaves no suffix to match. Redo may
      // follow a rejection only if the entire pending batch came back.
      #if LEGACY_PROMPT
        let pending = [UUID]()
      #elseif LEGACY_SUPPLEMENT_IMAGES
        let pending = expected.isEmpty ? chat.pendingUser?.photos.map(\.id) ?? [] : []
      #else
        let pending = expected.isEmpty ? chat.pendingPhotoIDs : []
      #endif
      let inverse = range.lowerBound..<(range.lowerBound + added.count)
      edits.registerUndo(withTarget: history) { [weak chat] history in
        guard let chat, !chat.ended, let input = history.editor, input.chat === chat,
          let range = DraftRecovery.photoRange(inverse, expected: expected, current: chat.photos.map(\.id),
            inserting: removed.map(\.id), pending: pending) else { return }
        input.replacePhotos(range, with: removed, in: chat)
      }
    }
    chat.photos = next
  }
  func appendToDraft(_ text: String, photos: [Attachment], in chat: Chat) {
    guard self.chat === chat, !chat.ended, !text.isEmpty || !photos.isEmpty else { return }
    // An image can finish while the user is choosing an IME candidate.
    if !text.isEmpty {
      finishComposition()
      syncDraft(chat.draft)
    }
    breakUndoCoalescing()
    let grouped = allowsUndo && !photos.isEmpty
    if grouped { edits.beginUndoGrouping() }
    if !text.isEmpty {
      insertText(text, replacementRange: NSRange(location: string.utf16.count, length: 0))
    }
    if !photos.isEmpty {
      let end = chat.photos.endIndex
      replacePhotos(end..<end, with: photos, in: chat)
    }
    breakUndoCoalescing()
    if grouped {
      edits.setActionName(text.isEmpty ? "添加图片" : "插入图文")
      edits.endUndoGrouping()
    }
  }
  func removePhoto(_ id: UUID, in chat: Chat) {
    guard self.chat === chat, !chat.ended, let i = chat.photos.firstIndex(where: { $0.id == id }) else { return }
    finishComposition()
    syncDraft(chat.draft)
    breakUndoCoalescing()
    replacePhotos(i..<(i + 1), with: [], in: chat)
    if allowsUndo { edits.setActionName("移除图片") }
  }
  func syncDraft(_ draft: String) {
    guard !hasMarkedText() else { return }
    lastText = draft
    let old = string
    guard !DraftRecovery.identical(old, draft) else { return }
    pendingPosition = nil
    let range = selectedRange()
    breakUndoCoalescing()
    string = draft
    edits.removeAllActions()
    if range.location != NSNotFound, DraftRecovery.prompt(in: draft, before: old) != nil {
      let shift = draft.utf16.count - old.utf16.count
      setSelectedRange(NSRange(location: range.location + shift, length: range.length))
      scrollRangeToVisible(selectedRange())
    }
  }
  override func didChangeText() {
    pendingPosition = nil
    super.didChangeText()
    commands?.edited()
    publishDraft()
  }
  func finishComposition() {
    guard hasMarkedText() else { return }
    unmarkText()
    didChangeText()
    if let chat { syncDraft(chat.draft) }
  }
  // A failed send restores the same attachments ahead of any new ones.
  // Newly pasted photos have fresh IDs and needn't wait for a render.
  fileprivate var submittedPhoto: UUID?
  fileprivate func submitVisibleDraft(action: (() -> Void)? = nil) {
    guard let chat, acceptsInput else { return }
    #if !LEGACY_IMAGE_IMPORT_QUEUE
      guard !chat.importingImages else { return }
    #endif
    let restored = DraftRecovery.prompt(in: chat.draft, before: lastText) != nil
    finishComposition()
    let first = chat.photos.first?.id
    if !restored && (first == nil || first != submittedPhoto) {
      if commands?.submit(chat, editor: self) != true { (action ?? send)?() }
      if let first, chat.photos.isEmpty {
        submittedPhoto = first
        // A photo-only submission leaves the editor string unchanged.
        // Do not let Redo put an already submitted image back in a draft.
        edits.removeAllActions()
      }
    }
    // Display a recovered prompt before allowing the next send. On a
    // successful send, clear the editor before the next keystroke.
    syncDraft(chat.draft)
  }
  // A deferred mount or page activation can run after the user starts
  // composing in another editor. Explicit search dismissal is separate.
  static func automaticFocusAllowed(in window: NSWindow) -> Bool {
    guard window.attachedSheet == nil else { return false }
    guard let editor = window.firstResponder as? NSTextView else { return true }
    return !editor.isFieldEditor && !editor.hasMarkedText()
  }
  // Returning from sidebar search doesn't activate the shelf again when
  // the selected chat hasn't changed. Skip any cached, hidden pages.
  static func focus(_ chat: Chat, in view: NSView) -> Bool {
    guard !view.isHidden else { return false }
    if let input = view as? MessageView, input.chat === chat {
      return input.window?.makeFirstResponder(input) == true
    }
    return view.subviews.contains { focus(chat, in: $0) }
  }
  // Command-Return goes through key equivalents before keyDown. Keep both
  // paths inside the focused editor so no cached page can consume a send.
  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if event.type == .keyDown, [36, 76].contains(event.keyCode),
      event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command {
      guard window?.firstResponder === self, acceptsInput, !hasMarkedText() else { return false }
      keyDown(with: event)
      return true
    }
    return super.performKeyEquivalent(with: event)
  }
  override func keyDown(with event: NSEvent) {
    guard acceptsInput else { return }
    if !hasMarkedText(), let chat, commands?.key(event, chat: chat, editor: self) == true { return }
    if [36, 76].contains(event.keyCode), !hasMarkedText() {
      let requireCommand = UserDefaults.standard.bool(forKey: "Tandem.commandReturn")
        && !(chat.map { commands?.items($0) != nil } ?? false)
      if !event.modifierFlags.isDisjoint(with: [.shift, .option, .control])
        || (requireCommand && !event.modifierFlags.contains(.command)) {
        insertNewline(nil)
      } else if !event.isARepeat {
        submitVisibleDraft()
      }
      return
    }
    super.keyDown(with: event)
  }
  override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
    if item.action == #selector(paste(_:)) {
      guard acceptsInput else { return false }
      let board = NSPasteboard.general
      let image = board.types?.contains(.fileURL) == true
        ? board.canReadObject(forClasses: [NSURL.self], options: ComposerImages.fileOptions)
        : board.canReadObject(forClasses: [NSImage.self], options: [:])
      if image { return true }
    }
    return super.validateUserInterfaceItem(item)
  }
  override func paste(_ sender: Any?) {
    guard acceptsInput else { return }
    if !attach(.general) { super.paste(sender) }
  }
  func attach(_ board: NSPasteboard) -> Bool {
    guard let chat, acceptsInput, let images = ComposerImages(from: board) else { return false }
    images.add(to: chat, via: self)
    // Consume failed image pastes too. Never insert the fallback filename.
    return true
  }

  override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
    super.acceptableDragTypes + [.fileURL, .png, .tiff]
  }
  override func updateDragTypeRegistration() {
    super.updateDragTypeRegistration()
    // AppKit unregisters all types for a plain text view. The composer
    // intentionally keeps rich text off, with pictures in a separate strip.
    if isEditable && !isRichText { registerForDraggedTypes(acceptableDragTypes) }
  }
  private var imageDrag: (chatID: UUID, batch: ComposerImages)?
  private func imageOperation(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard let chat, imageDrag?.chatID == chat.id else { return [] }
    return sender.draggingSourceOperationMask.intersection(.copy)
  }
  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    imageDrag = nil
    guard let chat, acceptsInput else { return [] }
    guard let images = ComposerImages(from: sender.draggingPasteboard) else {
      return super.draggingEntered(sender)
    }
    imageDrag = (chat.id, images)
    return imageOperation(sender)
  }
  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard acceptsInput else { return [] }
    guard imageDrag != nil else { return super.draggingUpdated(sender) }
    return imageOperation(sender)
  }
  override func draggingExited(_ sender: NSDraggingInfo?) {
    if imageDrag != nil { imageDrag = nil }
    else { super.draggingExited(sender) }
  }
  override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard acceptsInput else { return false }
    guard imageDrag != nil else { return super.prepareForDragOperation(sender) }
    return imageOperation(sender) == .copy
  }
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    defer { imageDrag = nil }
    guard acceptsInput else { return false }
    guard let images = imageDrag?.batch else { return super.performDragOperation(sender) }
    guard imageOperation(sender) == .copy, let chat, images.add(to: chat, via: self) else { return false }
    if let window, Self.automaticFocusAllowed(in: window) { window.makeFirstResponder(self) }
    return true
  }
  private var outsideClick: Any?
  func releaseFocus(at point: NSPoint) {
    guard let window, window.firstResponder === self,
      let scroll = enclosingScrollView, !scroll.bounds.contains(scroll.convert(point, from: nil))
    else { return }
    finishComposition()
    window.makeFirstResponder(nil)
  }
  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow == nil, window != nil {
      detached = chat
      detachDraft()
    }
    super.viewWillMove(toWindow: newWindow)
  }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let outsideClick { NSEvent.removeMonitor(outsideClick); self.outsideClick = nil }
    if let window {
      if let detached { bindDraft(detached) }
      outsideClick = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
        [weak self] event in
        if let self, event.window === self.window { self.releaseFocus(at: event.locationInWindow) }
        return event
      }
      DispatchQueue.main.async { [weak self, weak window] in
        guard let self, let window, self.window === window, !self.isHiddenOrHasHiddenAncestor,
          let chat = self.chat, Timeline.canResumeFocus(chat, in: window)
        else { return }
        window.makeFirstResponder(self)
      }
    }
  }
}
struct Composer: NSViewRepresentable {
  let chat: Chat
  let draft: String
  let firstPhoto: UUID?
  let commandReturn: Bool
  let sender: ComposerSender
  let send: () -> Void
  @ObservedObject private var reading = ReadingPreferences.shared

  func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize?
  {
    guard let width = proposal.width, width > 12, width.isFinite,
      let view = nsView.documentView as? MessageView else { return nil }
    return CGSize(width: width, height: view.draftHeight.measure(draft, width: width, font: reading.style.font()))
  }
  func makeNSView(context: Context) -> NSScrollView {
    let scroll = HoverEditorScroll()
    scroll.drawsBackground = false
    scroll.scrollerStyle = .overlay
    scroll.autohidesScrollers = true
    let view = MessageView(frame: scroll.contentView.bounds)
    view.setAccessibilityLabel("消息输入框")
    view.isRichText = false
    view.updateDragTypeRegistration()
    view.allowsUndo = true
    view.drawsBackground = false
    view.font = reading.style.font()
    view.textColor = .labelColor
    view.isAutomaticQuoteSubstitutionEnabled = false
    view.isAutomaticDashSubstitutionEnabled = false
    view.isVerticallyResizable = true
    view.autoresizingMask = [.width]
    view.textContainer?.widthTracksTextView = true
    scroll.documentView = view
    return scroll
  }
  func updateNSView(_ scroll: NSScrollView, context: Context) {
    guard let view = scroll.documentView as? MessageView else { return }
    view.bindDraft(chat)
    view.send = send
    sender.bind(view, firstPhoto: firstPhoto)
    let help = commandReturn ? "按 Command 和回车发送，按回车换行。"
      : "按回车发送，按 Shift 或 Option 和回车换行。"
    if view.accessibilityHelp() != help { view.setAccessibilityHelp(help) }
    if !view.hasMarkedText(), view.font != reading.style.font() {
      view.font = reading.style.font()
    }
  }
  static func dismantleNSView(_ scroll: NSScrollView, coordinator: ()) {
    (scroll.documentView as? MessageView)?.detachDraft()
  }
}

final class HoverEditorScroll: NSScrollView {
  private var tracking: NSTrackingArea?

  override func scrollWheel(with event: NSEvent) {
    (documentView as? MessageView)?.cancelRestoration()
    super.scrollWheel(with: event)
  }
  override func setFrameSize(_ newSize: NSSize) {
    let follow = frame.width != newSize.width && documentVisibleRect.maxY >= (documentView?.bounds.maxY ?? 0) - 1
    super.setFrameSize(newSize)
    // Rewrapping changes the document height after the clip view has resized.
    // Follow the last insertion point only if the user was already there.
    guard let editor = documentView as? MessageView else { return }
    if editor.restoringPosition {
      DispatchQueue.main.async { [weak editor] in editor?.restorePosition() }
      return
    }
    guard follow, window?.firstResponder === editor else { return }
    DispatchQueue.main.async { [weak editor, weak chat = editor.chat] in
      guard let editor, let chat, editor.chat === chat, !editor.restoringPosition,
        editor.window?.firstResponder === editor, !editor.hasMarkedText(),
        editor.selectedRange() == NSRange(location: editor.string.utf16.count, length: 0) else { return }
      guard let scroll = editor.enclosingScrollView else { return }
      let clip = scroll.contentView
      clip.scroll(to: NSPoint(x: 0, y: max(0, editor.bounds.height - clip.bounds.height)))
      scroll.reflectScrolledClipView(clip)
    }
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    let area = NSTrackingArea(
      rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited],
      owner: self, userInfo: nil)
    addTrackingArea(area)
    tracking = area
  }
  override func mouseEntered(with event: NSEvent) {
    super.mouseEntered(with: event)
    hasVerticalScroller = true
    flashScrollers()
  }
  override func mouseExited(with event: NSEvent) {
    super.mouseExited(with: event)
    hasVerticalScroller = false
  }
}
#endif
