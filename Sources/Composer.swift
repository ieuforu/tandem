import Foundation

// A rejected send or supplement prepends its original text to the draft.
// Preserve that prefix across edits only if the remaining source bytes
// still match what the editor last published.
enum DraftRecovery {
  static func prompt(in draft: String, before text: String) -> String? {
    guard draft.utf8.count > text.utf8.count else { return nil }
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

#if canImport(AppKit) && !DRAFT_TEST
import SwiftUI
import UniformTypeIdentifiers

#if LIVE
  @testable import TandemCore
#endif
// Finder can include a generic document icon alongside a file URL. Accept
// a file batch only if *all* items are image files. Other drags keep the
// standard NSTextView behavior, including moving text inside the editor.
@MainActor enum ComposerImages {
  case files([URL])
  case clipboard(NSPasteboard)

  static let fileOptions: [NSPasteboard.ReadingOptionKey: Any] = [
    .urlReadingFileURLsOnly: true, .urlReadingContentsConformToTypes: [UTType.image.identifier],
  ]
  init?(from board: NSPasteboard) {
    if board.types?.contains(.fileURL) == true {
      guard let urls = board.readObjects(forClasses: [NSURL.self], options: Self.fileOptions) as? [URL],
        !urls.isEmpty, urls.count == board.pasteboardItems?.count else { return nil }
      self = .files(urls)
    } else {
      guard board.canReadObject(forClasses: [NSImage.self], options: [:]) else { return nil }
      self = .clipboard(board)
    }
  }

  // Stage the whole batch before publishing it. Release temporary TIFF
  // representations between files, especially for Retina screenshots.
  @discardableResult func add(to chat: Chat) -> Bool {
    guard !chat.ended else { return false }
    var pending: [Attachment] = []
    func append(_ image: NSImage?) -> Bool {
      guard let tiff = image?.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
        let png = bitmap.representation(using: .png, properties: [:]) else { return false }
      pending.append(Attachment(data: png))
      return true
    }
    switch self {
    case .files(let urls):
      for url in urls {
        guard autoreleasepool(invoking: { append(NSImage(contentsOf: url)) }) else {
          chat.error = "无法读取「\(url.lastPathComponent)」，本次未添加图片。"
          return false
        }
      }
    case .clipboard(let board):
      guard let images = board.readObjects(forClasses: [NSImage.self], options: [:]) as? [NSImage],
        !images.isEmpty, images.count == board.pasteboardItems?.count,
        images.allSatisfy({ image in autoreleasepool { append(image) } }) else {
        chat.error = "无法读取剪贴板中的图片，本次未添加图片。"
        return false
      }
    }
    guard !pending.isEmpty else { return false }
    chat.photos.append(contentsOf: pending)
    return true
  }
}

// Send buttons and the keyboard must consult the same native editor,
// including a draft restored between SwiftUI updates.
@MainActor final class ComposerSender {
  private weak var editor: MessageView?
  func bind(_ input: MessageView, firstPhoto: UUID?) {
    editor = input
    if firstPhoto == input.submittedPhoto { input.submittedPhoto = nil }
  }
  func submit(_ chat: Chat) {
    guard let editor, editor.chat === chat, !editor.isHiddenOrHasHiddenAncestor else { return }
    editor.submitVisibleDraft()
  }
  // The click outside the editor commits its marked text and releases
  // focus. Return to that draft only after the preview sheet has closed.
  func resumeTyping(in chat: Chat) {
    DispatchQueue.main.async { [weak editor, weak chat] in
      guard let editor, let chat, !chat.ended, editor.chat === chat, !editor.isHiddenOrHasHiddenAncestor,
        let window = editor.window, window.isKeyWindow, window.attachedSheet == nil,
        !(window.firstResponder is NSTextView) else { return }
      window.makeFirstResponder(editor)
    }
  }
}

final class MessageView: NSTextView {
  weak var chat: Chat?
  var send: (() -> Void)?
  // Cached conversation pages share one NSWindow. Keep typing undo local
  // to the editor so it can't change a hidden conversation's draft.
  private lazy var edits: UndoManager = {
    let manager = UndoManager()
    for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
      NotificationCenter.default.addObserver(self, selector: #selector(historyChanged(_:)),
        name: name, object: manager)
    }
    return manager
  }()
  // An undo group can restore the backing store without going through the
  // normal typing path. Publish only after the entire group has been applied.
  @objc private func historyChanged(_ note: Notification) {
    publishDraft()
  }
  // While the IME owns the marked range we cannot replace the NSTextView.
  private var lastText = ""
  private func publishDraft() {
    guard let chat else { return }
    let value = string
    let merged = DraftRecovery.merge(value, replacing: lastText, in: chat.draft)
    lastText = value
    if let merged {
      if !SourceText.identical(chat.draft, merged) { chat.draft = merged }
      // Confirming a candidate can leave the model unchanged. Synchronize
      // once AppKit finishes the edit even if SwiftUI has no work to do.
      if !hasMarkedText() {
        DispatchQueue.main.async { [weak self, weak chat] in
          guard let self, let chat, self.chat === chat else { return }
          self.syncDraft(chat.draft)
        }
      }
    } else if !SourceText.identical(chat.draft, value) { chat.draft = value }
  }
  override var undoManager: UndoManager? { edits }
  func syncDraft(_ draft: String) {
    guard !hasMarkedText() else { return }
    lastText = draft
    let old = string
    guard !SourceText.identical(old, draft) else { return }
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
    super.didChangeText()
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
  fileprivate func submitVisibleDraft() {
    guard let chat, !chat.ended else { return }
    let restored = DraftRecovery.prompt(in: chat.draft, before: lastText) != nil
    finishComposition()
    let first = chat.photos.first?.id
    if !restored && (first == nil || first != submittedPhoto) {
      send?()
      if let first, chat.photos.isEmpty { submittedPhoto = first }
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
      guard window?.firstResponder === self, !isHiddenOrHasHiddenAncestor,
        window?.attachedSheet == nil, !hasMarkedText() else { return false }
      keyDown(with: event)
      return true
    }
    return super.performKeyEquivalent(with: event)
  }
  override func keyDown(with event: NSEvent) {
    if [36, 76].contains(event.keyCode), !hasMarkedText() {
      let requireCommand = UserDefaults.standard.bool(forKey: "Tandem.commandReturn")
      if !event.modifierFlags.isDisjoint(with: [.shift, .option])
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
      let board = NSPasteboard.general
      let image = board.types?.contains(.fileURL) == true
        ? board.canReadObject(forClasses: [NSURL.self], options: ComposerImages.fileOptions)
        : board.canReadObject(forClasses: [NSImage.self], options: [:])
      if image { return true }
    }
    return super.validateUserInterfaceItem(item)
  }
  override func paste(_ sender: Any?) {
    if !attach(.general) { super.paste(sender) }
  }
  func attach(_ board: NSPasteboard) -> Bool {
    guard let chat, let images = ComposerImages(from: board) else { return false }
    images.add(to: chat)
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
    guard let chat, imageDrag?.chatID == chat.id, !chat.ended, !isHiddenOrHasHiddenAncestor
    else { return [] }
    return sender.draggingSourceOperationMask.intersection(.copy)
  }
  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard let chat, let images = ComposerImages(from: sender.draggingPasteboard) else {
      imageDrag = nil
      return super.draggingEntered(sender)
    }
    imageDrag = (chat.id, images)
    return imageOperation(sender)
  }
  override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard imageDrag != nil else { return super.draggingUpdated(sender) }
    return imageOperation(sender)
  }
  override func draggingExited(_ sender: NSDraggingInfo?) {
    if imageDrag != nil { imageDrag = nil }
    else { super.draggingExited(sender) }
  }
  override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard imageDrag != nil else { return super.prepareForDragOperation(sender) }
    return imageOperation(sender) == .copy
  }
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    guard let images = imageDrag?.batch else { return super.performDragOperation(sender) }
    defer { imageDrag = nil }
    guard imageOperation(sender) == .copy, let chat, images.add(to: chat) else { return false }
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
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let outsideClick { NSEvent.removeMonitor(outsideClick); self.outsideClick = nil }
    if let window {
      outsideClick = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
        [weak self] event in
        if let self, event.window === self.window { self.releaseFocus(at: event.locationInWindow) }
        return event
      }
      DispatchQueue.main.async { [weak self, weak window] in
        guard let self, let window, self.window === window, self.chat?.ended == false,
          !self.isHiddenOrHasHiddenAncestor, Self.automaticFocusAllowed(in: window)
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
  func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize?
  {
    guard let width = proposal.width, width > 12, width.isFinite else { return nil }
    let text = draft + (draft.hasSuffix("\n") ? " " : "")
    let bounds = (text as NSString).boundingRect(
      with: NSSize(width: width - 10, height: CGFloat.greatestFiniteMagnitude),
      options: [.usesLineFragmentOrigin, .usesFontLeading],
      attributes: [.font: NSFont.systemFont(ofSize: 15)])
    return CGSize(width: width, height: min(118, max(22, ceil(bounds.height) + 3)))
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
    view.font = .systemFont(ofSize: 15)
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
    view.chat = chat
    view.send = send
    sender.bind(view, firstPhoto: firstPhoto)
    let help = commandReturn ? "按 Command 和回车发送，按回车换行。"
      : "按回车发送，按 Shift 或 Option 和回车换行。"
    if view.accessibilityHelp() != help { view.setAccessibilityHelp(help) }
    view.syncDraft(draft)
  }
}

final class HoverEditorScroll: NSScrollView {
  private var tracking: NSTrackingArea?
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
