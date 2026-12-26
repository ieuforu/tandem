import SwiftUI
import UniformTypeIdentifiers

#if LIVE
  @testable import TandemCore
#endif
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
  // Canonically equivalent source code can still have different bytes.
  // Use the same comparison for typing, history and external replacements.
  private func publishDraft() {
    guard let chat else { return }
    let value = string
    if !SourceText.identical(chat.draft, value) { chat.draft = value }
  }
  override var undoManager: UndoManager? { edits }
  func syncDraft(_ draft: String) {
    guard !hasMarkedText(), !SourceText.identical(string, draft) else { return }
    breakUndoCoalescing()
    string = draft
    edits.removeAllActions()
  }
  override func didChangeText() {
    super.didChangeText()
    publishDraft()
  }
  func finishComposition() {
    guard hasMarkedText() else { return }
    unmarkText()
    didChangeText()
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
  override func keyDown(with event: NSEvent) {
    if [36, 76].contains(event.keyCode), !hasMarkedText() {
      let requireCommand = UserDefaults.standard.bool(forKey: "Tandem.commandReturn")
      if event.modifierFlags.contains(.shift)
        || (requireCommand && !event.modifierFlags.contains(.command)) {
        insertNewline(nil)
      } else if !event.isARepeat {
        send?()
      }
      return
    }
    super.keyDown(with: event)
  }
  private var fileOptions: [NSPasteboard.ReadingOptionKey: Any] {
    [.urlReadingFileURLsOnly: true, .urlReadingContentsConformToTypes: [UTType.image.identifier]]
  }
  override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
    let board = NSPasteboard.general
    if item.action == #selector(paste(_:)),
      board.canReadObject(forClasses: [NSImage.self], options: [:])
        || board.canReadObject(forClasses: [NSURL.self], options: fileOptions)
    {
      return true
    }
    return super.validateUserInterfaceItem(item)
  }
  override func paste(_ sender: Any?) {
    if !attach(.general) { super.paste(sender) }
  }
  func attach(_ board: NSPasteboard) -> Bool {
    guard let chat else { return false }
    let images: [NSImage]
    if board.types?.contains(.fileURL) == true {
      // Finder can put a generic document icon in the TIFF representation.
      // Load the selected image files, never the icon that accompanies them.
      guard let urls = board.readObjects(forClasses: [NSURL.self], options: fileOptions) as? [URL],
        !urls.isEmpty else { return false }
      images = urls.compactMap { NSImage(contentsOf: $0) }
      guard images.count == urls.count else {
        chat.error = "无法读取复制的图片文件"
        return true
      }
    } else {
      guard let pasted = board.readObjects(forClasses: [NSImage.self], options: [:]) as? [NSImage],
        !pasted.isEmpty else { return false }
      images = pasted
    }
    var pending = chat.photos
    for image in images {
      guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
        let png = bitmap.representation(using: .png, properties: [:])
      else {
        chat.error = "无法读取剪贴板图片"
        return true
      }
      pending.append(Attachment(data: png))
    }
    chat.photos = pending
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
    view.setAccessibilityHelp("按回车发送，按 Shift 和回车换行。")
    view.isRichText = false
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
