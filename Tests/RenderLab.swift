import SwiftUI

// Compare the same scroll and paint sequence on either side of a change.
// Only the viewport is rasterized. Never ask TextKit for a range before
// painting, since that can force layout of the very prefix under test.
@MainActor enum RenderLab {
  static func run() throws {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
      styleMask: .borderless, backing: .buffered, defer: false)
    defer {
      window.contentView = nil
      precondition(!window.isVisible && !window.isKeyWindow)
    }
    func textView(_ root: NSView) -> SelectionView? {
      if let text = root as? SelectionView { return text }
      for child in root.subviews {
        if let text = textView(child) { return text }
      }
      return nil
    }
    func replay<Content: View>(_ label: String, _ content: Content, rows: Int) throws {
      let start = ScrollProbe.now()
      let doc = NSHostingView(rootView: content.fixedSize().background(.white).environment(\.colorScheme, .light))
      doc.setFrameSize(doc.fittingSize)
      let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: min(600, doc.frame.width), height: 300))
      scroll.documentView = doc
      window.setContentSize(scroll.frame.size)
      window.contentView = scroll
      scroll.layoutSubtreeIfNeeded()
      doc.layoutSubtreeIfNeeded()
      guard let text = textView(doc), text.bounds.height > CGFloat(rows) * 10,
        let bitmap = scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds)
      else { throw Issue("Missing long document in " + label) }
      let mounted = ScrollProbe.ms(start)
      var redraws = [Double]()
      for fraction: CGFloat in [1, 0.5, 0.51, 0.52, 0.2, 0.8, 0, 1] {
        let y = floor((text.bounds.height - 300) * fraction)
        let began = ScrollProbe.now()
        text.scrollToVisible(NSRect(x: 0, y: y, width: scroll.bounds.width, height: 300))
        scroll.layoutSubtreeIfNeeded()
        scroll.cacheDisplay(in: scroll.bounds, to: bitmap)
        redraws.append(ScrollProbe.ms(began))
        guard abs(text.visibleRect.minY - y) < 2 else { throw Issue("Bad scroll origin in " + label) }
        // Check for ink in the body, not in a line number gutter or scroller.
        let ink = stride(from: 6, to: bitmap.pixelsHigh - 6, by: 2).contains { py in
          stride(from: bitmap.pixelsWide / 8, to: bitmap.pixelsWide * 3 / 4, by: 2).contains { px in
            guard let pixel = bitmap.colorAt(x: px, y: py)?.usingColorSpace(.deviceRGB) else { return false }
            return pixel.alphaComponent > 0.8 && pixel.brightnessComponent < 0.5
          }
        }
        guard ink else { throw Issue("Blank viewport in " + label) }
      }
      print(label, "mount ms", mounted, "first bottom paint ms", redraws.removeFirst())
      HistoryStress.report(label + " viewport paints", redraws)
      window.contentView = nil
    }
    let code = (0..<10_000).map { "let sample\($0) = \($0) // visible row" }.joined(separator: "\n")
    try replay("10k code", CodeDocument(text: code, closed: true, showNumbers: true), rows: 10_000)
    let rows = (0..<2_000).map { ["第 \($0) 行", "\($0)", "\($0 * 3)"] }
    let start = ScrollProbe.now()
    let table = ReplyTypography.table(rows, [.leading, .center, .trailing])
    precondition(table.tabularRows == rows.count)
    print("2k table formatting ms", ScrollProbe.ms(start))
    try replay("2k table", SelectableRun(value: table.text, tableWidth: table.width, tabularRows: table.tabularRows,
      tableRowStarts: table.rowStarts)
      .frame(width: table.width), rows: rows.count)
    print("PASS long code and table first jump, reversal and nonblank viewport paints")
  }
}
