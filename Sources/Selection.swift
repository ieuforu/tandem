import AppKit
import SwiftUI

#if LIVE
  @testable import TandemCore
#endif

// The accessory belongs to the scroll container. A selected code line can
// sit in its own horizontal scroll view, so a row overlay would be clipped.
private struct CommentPill: View {
  let action: () -> Void
  var body: some View {
    Button(action: action) {
      HStack(spacing: 5) {
        Image(systemName: "bubble.left.fill").font(.system(size: 11))
        Text("Comment").font(.system(size: 13, weight: .medium))
      }.frame(width: 102, height: 30).contentShape(Capsule())
    }.buttonStyle(.plain)
      .background(.regularMaterial, in: Capsule())
      .surface(15)
      .overlay(Capsule().strokeBorder(.primary.opacity(0.12)).allowsHitTesting(false))
      .shadow(color: .black.opacity(0.14), radius: 9, y: 3)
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

@MainActor final class SelectionView: NSTextView {
  private weak var activeContainer: FeedContainer?
  var project: String?
  var isCode = false
  private var selecting = false

  // TextKit treats element.IsLoaded as one word. In a code block a double
  // click should pick just the identifier under the pointer.
  override func selectionRange(
    forProposedRange proposed: NSRange,
    granularity: NSSelectionGranularity
  ) -> NSRange {
    let standard = super.selectionRange(forProposedRange: proposed, granularity: granularity)
    guard isCode, granularity == .selectByWord, proposed.length <= 1,
      proposed.location < (string as NSString).length
    else { return standard }
    let source = string as NSString
    func identifier(_ index: Int) -> Bool {
      switch source.character(at: index) {
      case 48...57, 65...90, 95, 97...122: return true
      default: return false
      }
    }
    var start = proposed.location
    guard identifier(start) else { return standard }
    var end = start + 1
    while start > 0 && identifier(start - 1) { start -= 1 }
    while end < source.length && identifier(end) { end += 1 }
    return NSRange(location: start, length: end - start)
  }

  override func mouseDown(with event: NSEvent) {
    selecting = true
    activeContainer?.accessory.dismiss(from: self)
    super.mouseDown(with: event)
    selecting = false
    presentSelection()
  }
  override func keyDown(with event: NSEvent) {
    if event.keyCode == 53 {
      activeContainer?.accessory.dismiss(from: self)
      setSelectedRange(NSRange(location: selectedRange().location, length: 0))
      return
    }
    super.keyDown(with: event)
    presentSelection()
  }
  override func setSelectedRanges(
    _ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting flag: Bool
  ) {
    super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: flag)
    if !flag && !selecting && window?.firstResponder === self {
      presentSelection()
    }
  }
  override func resignFirstResponder() -> Bool {
    let done = super.resignFirstResponder()
    if done { activeContainer?.accessory.dismiss(from: self) }
    return done
  }
  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow == nil { activeContainer?.accessory.dismiss(from: self) }
    super.viewWillMove(toWindow: newWindow)
  }
  override func clicked(onLink link: Any, at charIndex: Int) {
    guard let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:)) else { return }
    if let scheme = url.scheme?.lowercased(), ["https", "http", "mailto"].contains(scheme) {
      NSWorkspace.shared.open(url)
    } else if let project, url.isFileURL || url.scheme == nil,
      let file = ProjectReader.local(
        url.path, root: URL(fileURLWithPath: project, isDirectory: true)),
      FileManager.default.fileExists(atPath: file.path)
    {
      NSWorkspace.shared.activateFileViewerSelecting([file])
    } else {
      NSSound.beep()
    }
  }
  func presentSelection() {
    activeContainer?.accessory.dismiss(from: self)
    let range = selectedRange()
    guard range.length > 0, range.location != NSNotFound, !isHiddenOrHasHiddenAncestor,
      let layoutManager, let textContainer
    else { return }
    var node = superview
    while let view = node, !(view is FeedContainer) { node = view.superview }
    guard let container = node as? FeedContainer else { return }
    let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
    let rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
      .offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y).intersection(visibleRect)
    guard !rect.isEmpty else { return }
    activeContainer = container
    container.accessory.show(self, in: container, bounds: convert(rect, to: container))
  }

  @objc func quoteSelection() {
    let range = selectedRange()
    guard !isHiddenOrHasHiddenAncestor, range.length > 0, range.location != NSNotFound,
      NSMaxRange(range) <= (string as NSString).length, let chat = activeContainer?.scroll?.chat,
      !chat.ended
    else { return }
    let text = (string as NSString).substring(with: range).replacingOccurrences(
      of: "\u{FFFC}", with: "")
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    let quote = text.components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
    chat.draft += (chat.draft.isEmpty ? "" : "\n\n") + quote + "\n\n"
    activeContainer?.accessory.dismiss(from: self)
    DispatchQueue.main.async { [weak chat, weak window] in
      guard let chat, !chat.ended, let root = window?.contentView else { return }
      @MainActor func editor(_ node: NSView) -> MessageView? {
        if node.isHidden { return nil }
        if let view = node as? MessageView, view.chat === chat { return view }
        for child in node.subviews { if let result = editor(child) { return result } }
        return nil
      }
      if let input = editor(root) {
        window?.makeFirstResponder(input)
        let caret = NSRange(location: input.string.utf16.count, length: 0)
        input.setSelectedRange(caret)
        input.scrollRangeToVisible(caret)
      }
    }
  }
}

struct SelectableRun: NSViewRepresentable {
  let value: NSAttributedString
  var project: String?
  var code = false
  func makeNSView(context: Context) -> SelectionView {
    let view = SelectionView(frame: .zero)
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
  func updateNSView(_ view: SelectionView, context: Context) {
    view.project = project
    view.isCode = code
    if let store = view.textStorage, !store.isEqual(to: value) { store.setAttributedString(value) }
  }
  func sizeThatFits(_ proposal: ProposedViewSize, nsView view: SelectionView, context: Context)
    -> CGSize?
  {
    guard let container = view.textContainer, let manager = view.layoutManager else { return nil }
    let proposed = proposal.width ?? 800
    let width: CGFloat = code ? 2_000_000 : max(1, min(proposed, 8_000))
    let size = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
    if container.containerSize != size { container.containerSize = size }
    manager.ensureLayout(for: container)
    let box = manager.usedRect(for: container)
    return CGSize(width: code ? ceil(box.width) + 2 : width, height: max(17, ceil(box.height)))
  }
}

@MainActor enum ReplyTypography {
  private static let cache = RenderMemo<NSAttributedString>(count: 1024, bytes: 4 << 20)
  private static let source = RenderMemo<NSAttributedString>(count: 96, bytes: 8 << 20)
  private static func paragraph(_ gap: CGFloat) -> NSParagraphStyle {
    let style = NSMutableParagraphStyle()
    style.lineSpacing = gap
    return style
  }
  static func prose(_ input: String) -> NSAttributedString {
    cache.value(input) {
      let output = NSMutableAttributedString()
      let parsed =
        (try? AttributedString(
          markdown: input,
          options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
        ?? AttributedString(input)
      let style = paragraph(9)
      var lastLink: URL?
      for run in parsed.runs {
        let token = String(parsed[run.range].characters)
        let kind = run.inlinePresentationIntent ?? []
        let weight: NSFont.Weight = kind.contains(.stronglyEmphasized) ? .bold : .regular
        var font =
          kind.contains(.code)
          ? NSFont.monospacedSystemFont(ofSize: 12.25, weight: weight)
          : NSFont.systemFont(ofSize: 14, weight: weight)
        if kind.contains(.emphasized) {
          font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        }
        var attrs: [NSAttributedString.Key: Any] = [
          .font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: style,
        ]
        if kind.contains(.strikethrough) {
          attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        if let link = run.link {
          attrs[.link] = link
          attrs[.foregroundColor] = NSColor.linkColor
          let ext = link.pathExtension.lowercased()
          if link != lastLink,
            [
              "swift", "cpp", "h", "hpp", "c", "go", "py", "js", "jsx", "ts", "tsx", "rs", "java",
              "json", "md", "css", "html",
            ].contains(ext)
          {
            let name = ext == "swift" ? "swift" : "chevron.left.forwardslash.chevron.right"
            if let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
              .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))?
              .withSymbolConfiguration(.init(paletteColors: [.linkColor]))
            {
              let attach = NSTextAttachment()
              attach.image = symbol
              attach.bounds = NSRect(x: 0, y: -1, width: 14, height: 12)
              let glyph = NSMutableAttributedString(attachment: attach)
              glyph.addAttributes(attrs, range: NSRange(location: 0, length: glyph.length))
              output.append(glyph)
              output.append(NSAttributedString(string: "\u{2009}", attributes: attrs))
            }
          }
        }
        lastLink = run.link
        output.append(NSAttributedString(string: token, attributes: attrs))
      }
      return output
    }
  }
  static func code(_ value: AttributedString) -> NSAttributedString {
    let key = String(value.characters)
    return source.value(key) {
      let output = NSMutableAttributedString()
      let font = NSFont.monospacedSystemFont(ofSize: 12.25, weight: .regular)
      let style = paragraph(9)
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
