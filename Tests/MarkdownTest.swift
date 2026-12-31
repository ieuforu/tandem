import SwiftUI
import WebKit

@main struct MarkdownTest {
  private static let functional = ProcessInfo.processInfo.environment["TANDEM_CI_SUITE"] == "functional"

  @MainActor static func main() async throws {
    checkParagraphs()
    checkQuotes()
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    formulas()
    let dir = URL(fileURLWithPath: CommandLine.arguments[1])
    try replyLinks(in: dir)
    copyLinks()
    checkReadingStyle()
    checkSpacing()
    checkCoreTextProse()
    checkHoverScope()
    try checkTableDrag(in: dir)
    checkStreamingTables()
    checkTableStream()
    checkCodeSelection()
    checkCodeWindow()
    await checkScrollPriority()
    checkInterruptedCode()
    try await checkDocumentPreviews(in: dir)
    checkSourceQuote(in: dir.resolvingSymlinksInPath())
    try await checkQuoteShortcut(in: dir.resolvingSymlinksInPath())
    if CommandLine.arguments.contains("--headless") {
      let hidden = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 740, height: 580),
        styleMask: .borderless, backing: .buffered, defer: false)
      try await tables(in: hidden, output: dir)
      hidden.contentView = nil
      precondition(app.windows.allSatisfy { !$0.isVisible })
      print("PASS Markdown checks without ordering any windows")
      return
    }
    let source = """
      ## 标题
      你好，**世界** [链接](https://example.org)
      > 引用
      - [x] 任务完成

      | 表头 | 数字 |
      | :--- | ---: |
      | `a|b` | 42 |
      """
    func waitForWorker() async throws {
      for _ in 0..<1000 {
        if !RichReply.workerBusy { return }
        try await Task.sleep(for: .milliseconds(2))
      }
      preconditionFailure("preparation stalled")
    }
    let heavy = (1...(functional ? 12 : 90)).map { "第 \($0) 行 **测试**" }.joined(separator: "\n")
    RichReply.prefetch([heavy, "旧的请求"])
    RichReply.prefetch([])
    RichReply.prefetch([source, source])
    try await waitForWorker()
    precondition(!RichReply.warmed(heavy, inline: "第 1 行 **测试**"))
    precondition(!RichReply.warmed("旧的请求", inline: "旧的请求"))
    for key in ["标题", "你好，**世界** [链接](https://example.org)", "引用", "任务完成", "`a|b`", "42"] {
      precondition(RichReply.warmed(source, inline: key))
      precondition(RichReply.parsedInline(key) == ReplyMarkdown.inline(key))
    }
    if functional {
      RichReply.prefetch([source, source])
    } else {
      let start = CACurrentMediaTime()
      for _ in 0..<1000 { RichReply.prefetch([source, source]) }
      print("1000 warm requests ms", (CACurrentMediaTime() - start) * 1000)
    }
    precondition(!RichReply.workerBusy)
    let text = source + "\n\n```swift\nlet result = 42\n```\n\n完成"
    RichReply.prefetch([String(repeating: "a", count: 17000), text])
    try await waitForWorker()
    precondition(RichReply.warmedCode("let result = 42"))
    let spellings = ["let s = \"é\"", "let s = \"e\u{301}\""]
    RichReply.prefetch([spellings.map { "```swift\n\($0)\n```" }.joined(separator: "\n\n")])
    try await waitForWorker()
    for code in spellings + spellings.reversed() {
      let rendered = RichReply.highlight(code)
      precondition(String(rendered.characters).utf8.elementsEqual(code.utf8))
    }
    RichReply.prefetch(["```swift\nlet open = 42"])
    try await waitForWorker()
    precondition(!RichReply.warmedCode("let open = 42"))
    let host = NSHostingView(rootView: RichReply(text: text)
      .padding(20).frame(width: 520).background(.white).environment(\.colorScheme, .light))
    host.setFrameSize(host.fittingSize)
    let window = NSWindow(contentRect: host.bounds, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    window.alphaValue = 0
    window.orderFront(nil)
    try await Task.sleep(for: .milliseconds(100))
    host.layoutSubtreeIfNeeded()
    precondition(host.bounds.height > 200)
    let image = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: image)
    try image.representation(using: .png, properties: [:])!.write(
      to: dir.appendingPathComponent("markdown.png"))
    await codeDocuments()
    try await outgoingBubbles(in: window)
    try await liveParagraph(in: window)
    try await preparedParagraph(in: window)
    try await tables(in: window, output: dir)
    try await checkDrag(output: dir)
    try await checkLinkedPictures(in: dir)
    print("PASS background prefetch, cancellation, cache reuse and Markdown layout")
  }

  @MainActor static func checkReadingStyle() {
    let domain = "Tandem.StyleTest." + UUID().uuidString
    let store = UserDefaults(suiteName: domain)!
    defer { store.removePersistentDomain(forName: domain) }
    let writer = ReadingPreferences(defaults: store)
    let reader = ReadingPreferences(defaults: store)
    let initial = ReadingStyle()
    precondition(initial.size == 15 && initial.column == 736 && initial.lineGap == 6)
    var other = initial
    other.code = .menlo
    other.bodySize = 19
    other.codeSize = 16
    other.width = .wide
    other.density = .relaxed
    other.tracking = .loose
    writer.set(other)
    precondition(reader.style == other && ReadingPreferences(defaults: store).style == other)
    precondition(other.column > initial.column && other.lineGap > initial.lineGap)
    other.tracking = .automatic
    writer.set(other)
    // v1 persisted the six original fields but no tracking override.
    let stored = try! JSONSerialization.jsonObject(with: store.data(forKey: ReadingPreferences.key)!) as! [String: Any]
    precondition(stored["trackingOverride"] == nil && ReadingPreferences(defaults: store).style == other)
    writer.zoom(0)
    precondition(reader.style.bodySize == 15 && reader.style.codeSize == 13 && reader.style.code == .menlo)
    store.set(Data([0]), forKey: ReadingPreferences.key)
    precondition(ReadingPreferences(defaults: store).style == initial)

    let preferences = ReadingPreferences.shared
    let saved = preferences.style
    defer { preferences.set(saved) }
    let liveTable = ReplyTypography.TableBuffer()
    func verify(_ style: ReadingStyle) {
      preferences.set(style)
      func font(_ string: NSAttributedString) -> NSFont {
        string.attribute(.font, at: 0, effectiveRange: nil) as! NSFont
      }
      precondition(font(ReplyTypography.prose("Hello")).pointSize == style.size)
      precondition(font(ReplyTypography.prose("Hello", live: true)).pointSize == style.size)
      precondition(font(ReplyTypography.prose("`let`")).pointSize == CGFloat(style.codeSize))
      precondition(font(ReplyTypography.code("let", RichReply.highlight("let"))).pointSize == CGFloat(style.codeSize))
      let rows = [["Key"], ["Value"]]
      precondition(font(ReplyTypography.table(rows, [.leading]).text).pointSize == style.size - 1.5)
      let live = ReplyTypography.table(rows, [.leading], streaming: true, buffer: liveTable)
      precondition(font(live.text).pointSize == style.size - 1.5)
    }
    verify(initial)
    verify(other)
    verify(initial)
    var previousHeight: CGFloat = 0
    for density in ReadingStyle.Density.allCases {
      var style = initial
      style.density = density
      verify(style)
      let height = SelectionView.tableHeight(4)
      precondition(height > previousHeight)
      previousHeight = height
      let wrapped = ReplyTypography.table([["列"], ["**中英 Text**"]], [.leading], streaming: true, buffer: liveTable)
      let para = wrapped.text.attribute(.paragraphStyle, at: wrapped.text.length - 1, effectiveRange: nil) as! NSParagraphStyle
      precondition(para.textBlocks.first?.width(for: .padding, edge: .minY) == style.tablePadding - 1)
    }
    print("PASS typography persistence, zoom, reset, and reply, code and table cache invalidation")
  }

  @MainActor static func checkSpacing() {
    let preferences = ReadingPreferences.shared
    let saved = preferences.style
    defer { preferences.set(saved) }
    var style = ReadingStyle()
    preferences.set(style)
    func tracking(_ text: NSAttributedString, _ location: Int) -> CGFloat {
      (text.attribute(.tracking, at: location, effectiveRange: nil) as? NSNumber)?.doubleValue ?? 0
    }
    let sample = "已导出3个PNG文件"
    let value = NSMutableAttributedString(attributedString: ReplyTypography.prose(sample))
    let unspaced = value.size().width
    MixedScriptSpacing.apply(to: value)
    let expected = [2, 3, 4, 7]
    precondition((0..<value.length).filter { tracking(value, $0) > 0 } == expected)
    precondition(abs(value.size().width - unspaced - style.size / 8 * 4) < 0.1)
    let native = style.spaced(AttributedString(sample))
    for location in 0..<value.length {
      let range = Range<AttributedString.Index>(NSRange(location: location, length: 1), in: native)!
      precondition(native[range].tracking ?? 0 == tracking(value, location))
    }
    for literal in ["第 3 次", "中文，Swift。", "中１文", "进度1️⃣完成", "图👩‍💻片", "e\u{301} 👍"] {
      MixedScriptSpacing.boundaries(literal) { _ in preconditionFailure(literal) }
    }
    let mixed = "𠮷A文e\u{301}本"
    var ranges: [NSRange] = []
    MixedScriptSpacing.boundaries(mixed) { ranges.append($0) }
    precondition(ranges == [NSRange(location: 0, length: 2), NSRange(location: 2, length: 1),
      NSRange(location: 3, length: 1), NSRange(location: 4, length: 2)])
    let marked = "看**API**和[Swift](https://example.org)或`中A文`"
    let rich = NSMutableAttributedString(attributedString: ReplyTypography.prose(marked))
    MixedScriptSpacing.apply(to: rich)
    precondition(rich.string == "看API和Swift或中A文")
    precondition(tracking(rich, 0) > 0 && tracking(rich, 3) > 0 && tracking(rich, 4) > 0 && tracking(rich, 9) > 0)
    precondition(tracking(rich, 11) == 0 && tracking(rich, 12) == 0)
    precondition(rich.attribute(.link, at: 5, effectiveRange: nil) != nil)
    for rows in [[["中A文"]], [["**中A文**"]], Array(repeating: ["中A文"], count: 130)] {
      let table = ReplyTypography.table(rows, [.leading]).text
      precondition(tracking(table, 0) > 0 && tracking(table, 1) > 0)
    }
    let view = SelectableRun.makeTextView()
    view.textStorage!.setAttributedString(value)
    view.setSelectedRange(NSRange(location: 0, length: value.length))
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    precondition(view.writeSelection(to: board, types: view.writablePasteboardTypes))
    precondition(board.string(forType: .string) == sample && view.quotedText(in: view.selectedRange()) == sample)
    style.width = .wide
    preferences.set(style)
    for density in ReadingStyle.Density.allCases {
      style.density = density
      preferences.set(style)
      let gaps = [540, 660, 840].map { width -> CGFloat in
        let line = ReplyTypography.prose("测量", width: CGFloat(width))
        let paragraph = line.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as! NSParagraphStyle
        return paragraph.lineSpacing
      }
      precondition(gaps[0] < gaps[1] && gaps[1] < gaps[2])
      precondition(style.lineGap(for: 9999) == gaps[2])
    }
    style.tracking = .loose
    preferences.set(style)
    let title = ReplyTypography.heading("标题 `API`", size: 20)
    precondition(tracking(title, 0) < 0 && tracking(title, 3) == 0)
    precondition((title.attribute(.font, at: 3, effectiveRange: nil) as! NSFont).pointSize == 13)
    precondition(tracking(ReplyTypography.prose("正文"), 0) > 0)
    precondition(tracking(ReplyTypography.code("中A文", RichReply.highlight("中A文")), 0) == 0)
    style.tracking = .tight
    preferences.set(style)
    precondition(tracking(ReplyTypography.prose("正文"), 0) < 0)
    print("PASS mixed-script glyph advances, exact copy, Unicode, code, tables, headings, width and tracking")
  }

  @MainActor static func checkQuoteShortcut(in root: URL) async throws {
    let chat = Chat(.codex, Session(id: "preview", title: "Demo", cwd: root.path), root.path)
    let file = root.appendingPathComponent("Selection.swift")
    let source = "let first = 1\nlet second = 2\nlet third = 3\n"
    try Data(source.utf8).write(to: file)
    let doc = ReplyDocument(file: file, root: root, format: .source, line: 3, column: 5)
    let host = NSHostingView(rootView: DocumentPreview(document: doc, chat: chat))
    host.setFrameSize(host.fittingSize)
    let window = NSWindow(contentRect: host.bounds, styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer { window.contentView = nil; chat.close() }
    func editor(_ view: NSView) -> NSTextView? {
      if let text = view as? NSTextView, text.string == source { return text }
      for child in view.subviews { if let value = editor(child) { return value } }
      return nil
    }
    for _ in 0..<200 {
      try await Task.sleep(for: .milliseconds(20))
      host.layoutSubtreeIfNeeded()
      guard let text = editor(host) else { continue }
      let third = (source as NSString).range(of: "third")
      precondition(text.selectedRange().location == third.location)
      // SwiftUI can keep the original shortcut action after a range change.
      text.setSelectedRange((source as NSString).range(of: "first"))
      host.layoutSubtreeIfNeeded()
      text.setSelectedRange(third)
      host.layoutSubtreeIfNeeded()
      let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
        characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
      precondition(window.performKeyEquivalent(with: key))
      precondition(!window.isVisible && chat.draft == "> Selection.swift:3\n> third\n\n" && !chat.running)
      print("PASS source line and column, Command-Return quotes only the latest range without sending")
      return
    }
    throw Issue("Source preview did not load")
  }

  @MainActor static func checkSourceQuote(in root: URL) {
    let chat = Chat(.codex, Session(id: "original", title: "预览", cwd: root.path), root.path)
    let other = Chat(.codex, nil, root.path)
    defer { chat.close(); other.close() }
    let file = root.appendingPathComponent("Sources/示例.swift")
    let selection = SourceExcerpt(text: "let 名 = \"🙂\"\r\n  return 名", firstLine: 3, lastLine: 4)
    let quote = SourceQuote(chat)
    let photo = Attachment(data: Data([1, 2]))
    chat.photos = [photo]
    chat.draft = "草稿\n"
    precondition(!quote.insert(selection, from: file, into: other) && other.draft.isEmpty)
    precondition(!quote.insert(selection, from: root.deletingLastPathComponent().appendingPathComponent("x.swift"), into: chat))
    precondition(quote.insert(selection, from: file, into: chat))
    let expected = "草稿\n\n> Sources/示例.swift:3-4\n> let 名 = \"🙂\"\n>   return 名\n\n"
    precondition(chat.draft == expected && chat.photos.map(\.id) == [photo.id] && !chat.running && chat.lines.isEmpty)
    chat.sessionID = "different"
    precondition(!quote.insert(selection, from: file, into: chat) && chat.draft == expected)
    print("PASS code selections append with relative line ranges, keep attachments and reject stale destinations")
  }

  @MainActor static func checkDocumentPreviews(in dir: URL) async throws {
    let root = dir.resolvingSymlinksInPath()
    let image = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/a2kAAAAASUVORK5CYII="
    let html = """
      <!doctype html><h1>Report</h1><script>document.title='script ran'</script>
      <img src="data:image/png;base64,\(image)">
      <!--\(String(repeating: "a", count: 300_000))--><p id="end">Complete</p>
      """
    let samples: [(String, ReplyDocument.Format, String)] = [
      ("PR report.HTML", .html, html), ("记录.md", .markdown, "# Result\n\n**ok**"),
      ("code.patch", .patch, "@@ -1 +1 @@\n-old\n+new"), ("build.log", .text, "ok\n"),
      ("App.swift", .source, "// 示例\nlet answer = 42"), ("说明.PDF", .pdf, "%PDF-1.7\n"),
    ]
    let view = SelectableRun.makeTextView()
    var result: ReplyLink.Preview?
    var openedFolder: URL?
    view.openReplyURL = ReplyLink.action(project: root.path, openFolder: {
      openedFolder = $0
      return true
    }) { result = $0 }
    let folder = root.appendingPathComponent("项目 Tandem.md", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let absolute = String(folder.absoluteString.dropLast())
    for (target, expected) in [(absolute, folder), (folder.absoluteString, folder),
      ("./项目%20Tandem.md", folder), (root.absoluteString, root), (".", root)] {
      let text = ReplyTypography.prose("[打开 Tandem 项目](\(target))")
      let index = (text.string as NSString).range(of: "打开").location
      let url = text.attribute(.link, at: index, effectiveRange: nil) as! URL
      precondition(ReplyLink(url, project: root.path) == .folder(expected))
      view.textStorage?.setAttributedString(text)
      openedFolder = nil
      view.clicked(onLink: url, at: index)
      precondition(openedFolder?.path == expected.path && result == nil)
    }
    print("PASS project and subfolder links open the folder through the Finder action")
    for (name, format, body) in samples {
      let file = root.appendingPathComponent(name)
      try Data(body.utf8).write(to: file)
      let text = ReplyTypography.prose("[预览](\(file.absoluteString))")
      let index = (text.string as NSString).range(of: "预览").location
      let url = text.attribute(.link, at: index, effectiveRange: nil) as! URL
      let doc = ReplyDocument(file: file, root: root, format: format)
      precondition(ReplyLink(url, project: root.path) == .document(doc))
      view.textStorage?.setAttributedString(text)
      result = nil
      view.clicked(onLink: url, at: index)
      precondition(result == .document(doc))
      if format == .html { try await checkOfflineReport(doc) }
    }
    let source = root.appendingPathComponent("App.swift")
    for target in ["App.swift:2:5", "./App.swift#L2C5"] {
      let text = ReplyTypography.prose("[源码](\(target))")
      let index = (text.string as NSString).range(of: "源码").location
      let url = text.attribute(.link, at: index, effectiveRange: nil) as! URL
      let doc = ReplyDocument(file: source, root: root, format: .source, line: 2, column: 5)
      precondition(ReplyLink(url, project: root.path) == .document(doc))
      precondition(text.string.contains("\u{FFFC}\u{2009}源码"))
      view.textStorage?.setAttributedString(text)
      result = nil
      view.clicked(onLink: url, at: index)
      precondition(result == .document(doc))
    }
    let inline = ReplyTypography.prose("`App.swift:2:5`")
    precondition(inline.string == "App.swift:2:5")
    let location = inline.attribute(.link, at: 0, effectiveRange: nil) as! URL
    view.textStorage?.setAttributedString(inline)
    result = nil
    view.clicked(onLink: location, at: 0)
    precondition(result == .document(ReplyDocument(file: source, root: root, format: .source, line: 2, column: 5)))
    for plain in ["App.swift", "run App.swift:2", "localhost:8080", "https://example.org/App.swift#L2"] {
      precondition(ReplyLink.sourceLocation(plain) == nil)
    }
    for missing in ["removed.md", "removed.pdf", "removed.swift:12", "./removed.tsx:3:1"] {
      result = nil
      view.clicked(onLink: URL(string: missing)!, at: 0)
      precondition(result == .unavailable)
    }
    for ext in ["html", "HTM", "md", "markdown", "txt", "log", "diff", "patch"] {
      precondition(ReplyDocument.Format(root.appendingPathComponent("a." + ext)) != nil)
    }
    for name in ["a.swift", "a.JS", "a.ts", "a.tsx", "a.py", "a.go", "a.rs", "a.sh", "a.cpp",
      "a.json", "a.yml", "Dockerfile", "Makefile", ".gitignore", ".editorconfig"] {
      precondition(ReplyDocument.Format(root.appendingPathComponent(name)) == .source)
    }
    for ext in ["app", "command", "dylib", "zip", "bin"] {
      precondition(ReplyDocument.Format(root.appendingPathComponent("a." + ext)) == nil)
    }
    print("PASS document link clicks, formats and missing file feedback")
  }

  @MainActor static func checkOfflineReport(_ document: ReplyDocument) async throws {
    let host = NSHostingView(rootView: DocumentPreview(document: document))
    host.setFrameSize(host.fittingSize)
    let window = NSWindow(contentRect: host.bounds, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    defer { window.contentView = nil }
    func find(_ node: NSView) -> WKWebView? {
      if let web = node as? WKWebView { return web }
      for child in node.subviews { if let web = find(child) { return web } }
      return nil
    }
    for _ in 0..<200 {
      try await Task.sleep(for: .milliseconds(50))
      host.layoutSubtreeIfNeeded()
      guard let web = find(host), web.url != nil, !web.isLoading else { continue }
      precondition(!window.isVisible && !web.configuration.websiteDataStore.isPersistent)
      precondition(!web.configuration.defaultWebpagePreferences.allowsContentJavaScript)
      // Query the fixture from the test process. The report's script must never run.
      let complete = try await web.evaluateJavaScript("""
        document.title !== 'script ran' && document.getElementById('end')?.innerText === 'Complete'
          && document.images[0]?.naturalWidth === 1
        """)
      precondition(complete as? Bool == true)
      print("PASS static WebKit preview, embedded image, disabled scripts and untruncated report")
      return
    }
    throw Issue("Offline report did not load")
  }

  @MainActor static func checkLinkedPictures(in dir: URL) async throws {
    let chat = Chat(.codex, Session(id: "links", title: "图片链接", cwd: dir.path), dir.path)
    chat.ready = true
    chat.opened = true
    chat.historyReady = true
    chat.lines = [Line(id: "t/a", kind: .agent,
      text: "[浅色效果](markdown.png)")]
    let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 900, height: 680),
      styleMask: .borderless, backing: .buffered, defer: false)
    let host = NSHostingView(rootView: Conversation(chat: chat, collapsed: false, meter: Meter()))
    window.contentView = host
    window.alphaValue = 0
    window.orderFront(nil)
    defer { chat.close(); window.orderOut(nil) }
    try await Task.sleep(for: .milliseconds(400))
    host.layoutSubtreeIfNeeded()
    func find(_ node: NSView) -> SelectionView? {
      if let text = node as? SelectionView, text.string.contains("浅色效果") { return text }
      for child in node.subviews { if let result = find(child) { return result } }
      return nil
    }
    guard let text = find(host), let layout = text.layoutManager, let container = text.textContainer
    else { throw Issue("Missing image links") }
    let index = (text.string as NSString).range(of: "浅色效果").location + 1
    guard let url = text.textStorage?.attribute(.link, at: index, effectiveRange: nil) as? URL
    else { throw Issue("Missing link target") }
    let glyph = layout.glyphIndexForCharacter(at: index)
    let bounds = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
    let point = text.convert(NSPoint(x: bounds.midX + text.textContainerOrigin.x,
      y: bounds.midY + text.textContainerOrigin.y), to: nil)
    let event = NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
      context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    let menu = text.menu(for: event)
    menu?.update()
    guard menu?.item(withTitle: "在访达中显示")?.isEnabled == true,
      menu?.item(withTitle: "预览图片")?.isEnabled == true else { throw Issue("Missing image actions") }
    text.clicked(onLink: url, at: index)
    for _ in 0..<75 where window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(20)) }
    guard let sheet = window.attachedSheet else { throw Issue("Missing linked image preview") }
    window.endSheet(sheet)
    print("PASS project image link presents a sheet and offers Finder in the context menu")
  }

  @MainActor static func checkCoreTextProse() {
    guard !NSWorkspace.shared.isVoiceOverEnabled else { return }
    let key = "Tandem.coreTextProse", defaults = UserDefaults.standard
    let old = defaults.object(forKey: key)
    defer { defaults.set(old, forKey: key) }
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 180),
      styleMask: .borderless, backing: .buffered, defer: false)
    func find(_ node: NSView) -> SelectionView? {
      if let text = node as? SelectionView { return text }
      for child in node.subviews { if let result = find(child) { return result } }
      return nil
    }
    func mounted(_ source: String, experiment: Bool, live: Bool = false) -> SelectionView {
      defaults.set(experiment, forKey: key)
      let run = SelectableRun(value: ReplyTypography.prose(source), appending: live,
        position: ReplyPosition(section: 0, line: 0, breaks: 1, last: true, marker: ""))
      let host = NSHostingView(rootView: run.frame(width: 240).fixedSize(horizontal: false, vertical: true))
      window.contentView = host
      host.layoutSubtreeIfNeeded()
      return find(host)!
    }
    func bitmap(_ view: SelectionView) -> Data {
      let context = CGContext(data: nil, width: 480, height: 360, bitsPerComponent: 8,
        bytesPerRow: 1920, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
      context.translateBy(x: 0, y: 360)
      context.scaleBy(x: 2, y: -2)
      NSGraphicsContext.saveGraphicsState()
      NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
      view.draw(view.bounds)
      NSGraphicsContext.restoreGraphicsState()
      return Data(bytes: context.data!, count: context.bytesPerRow * context.height)
    }
    for source in ["Wrap this message onto multiple lines, with ligatures like office.",
      "这是一段需要自动折行的中文正文，检查标点和字体回退。", "Tandem支持中英文混排，包含123个数字。"] {
      let original = mounted(source, experiment: false)
      let pixels = bitmap(original)
      let view = mounted(source, experiment: true)
      precondition(view.bounds == original.bounds && pixels.contains { $0 != 0 })
      precondition(bitmap(view) == pixels)
      let hits = view.glyphReplays
      precondition(bitmap(view) == pixels && view.glyphReplays == hits + 1)
      let range = NSRange(location: 0, length: 2)
      view.setSelectedRange(range)
      _ = bitmap(view)
      precondition(view.selectedRange() == range && view.glyphReplays == hits + 1)
      view.setSelectedRange(NSRange(location: 0, length: 0))
      view.layoutManager!.addTemporaryAttribute(.backgroundColor, value: NSColor.yellow,
        forCharacterRange: NSRange(location: 3, length: 2))
      precondition(bitmap(view) != pixels && view.glyphReplays == hits + 1)
    }
    for (source, live) in [("still writing", true), ("**strong**", false), ("emoji 🙂", false)] {
      let view = mounted(source, experiment: true, live: live)
      _ = bitmap(view)
      _ = bitmap(view)
      precondition(view.glyphReplays == 0)
    }
    print("PASS opt-in CoreText Chinese, English and mixed-script pixels, selection and fallback")
  }

  @MainActor static func checkHoverScope() {
    let hover = MessageHover()
    func observe(_ target: MessageHover.Target) -> DispatchSemaphore {
      let notice = DispatchSemaphore(value: 0)
      _ = withObservationTracking { hover[target] } onChange: { notice.signal() }
      return notice
    }
    let first = hover.tracking(.turn("é"), owner: UUID())
    let second = hover.tracking(.turn("é"), owner: UUID())
    let next = hover.tracking(.turn("e\u{301}"), owner: UUID())
    first.wrappedValue = true
    let leaving = observe(.turn("é")), entering = observe(.turn("e\u{301}"))
    let other = observe(.user("é"))
    second.wrappedValue = true
    first.wrappedValue = false
    precondition(leaving.wait(timeout: .now()) == .timedOut && entering.wait(timeout: .now()) == .timedOut)
    next.wrappedValue = true
    precondition(leaving.wait(timeout: .now()) == .success && entering.wait(timeout: .now()) == .success)
    let cleared = observe(.turn("e\u{301}"))
    hover.clear()
    precondition(cleared.wait(timeout: .now()) == .success && other.wait(timeout: .now()) == .timedOut)
    print("PASS only the old and new message footers react to hover changes")
  }

  @MainActor static func checkTableDrag(in root: URL) throws {
    let chat = Chat(.codex, Session(id: "table-selection", title: "表格", cwd: root.path), root.path)
    chat.ready = true
    chat.historyReady = true
    chat.opened = true
    let answer = """
      开始正文
      - 列表

      | 名称 | 数值 | 甲 | 乙 | 丙 | 丁 | 戊 | 己 |
      | --- | ---: | --- | --- | --- | --- | --- | --- |
      | 速度 | 120 | 1 | 2 | 3 | 4 | 5 | 6 |

      | **备注** | 单位 |
      | --- | --- |
      | 帧率 | Hz |

      结束正文

      ```
      let other = 0
      ```

      代码后
      """
    chat.lines = [Line(id: "prev/a", kind: .agent, text: "上一条"),
      Line(id: "t/a", kind: .agent, text: answer)]
    let host = FeedContainer(frame: NSRect(x: 0, y: 0, width: 780, height: 750))
    let feed = FeedScroll(chat, saved: nil)
    host.install(feed)
    let window = NSWindow(contentRect: host.bounds, styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally(); window.contentView = nil; chat.close() }
    feed.update(Timeline(chat: chat, pending: nil, arriving: nil, phase: .done, jump: 0,
      footer: 64, follow: .constant(true))) { _ in }
    host.layoutSubtreeIfNeeded()
    func find(_ node: NSView) -> SelectionView? {
      if let view = node as? SelectionView, view.string == "开始正文" { return view }
      for child in node.subviews { if let view = find(child) { return view } }
      return nil
    }
    guard let first = find(host) else { throw Issue("Missing paragraph before tables") }
    let runs = feed.selectionNeighbors(of: first)
    guard runs.count == 5, runs[2].tabularRows == 2, runs[3].isTable, runs[3].tabularRows == 0,
      let last = runs.last, last.string == "结束正文"
    else { throw Issue("Wrong selection chain \(runs.map(\.string))") }
    precondition(runs[2].enclosingScrollView !== feed) // Horizontal scroll inside the feed.
    func point(_ view: SelectionView, _ token: String) -> NSPoint {
      let range = (view.string as NSString).range(of: token)
      let manager = view.layoutManager!
      let rect = manager.boundingRect(forGlyphRange: manager.glyphRange(forCharacterRange: range,
        actualCharacterRange: nil), in: view.textContainer!)
      return view.convert(NSPoint(x: rect.minX + view.textContainerOrigin.x + 1,
        y: rect.midY + view.textContainerOrigin.y), to: nil)
    }
    func drag(_ source: SelectionView, _ from: String, _ destination: SelectionView, _ to: String,
      _ expected: String) throws {
      func event(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
      }
      let end = point(destination, to)
      source.mouseDown(with: event(.leftMouseDown, point(source, from)))
      source.mouseDragged(with: event(.leftMouseDragged, end))
      if source === first && destination === last || source === last && destination === first {
        // Shrink and grow the painted prefix/suffix in a neighbouring view.
        let forward = source === first
        let manager = destination.layoutManager!
        func painted(_ index: Int) -> Bool {
          manager.temporaryAttribute(.backgroundColor, atCharacterIndex: index, effectiveRange: nil) != nil
        }
        let held = forward ? 0 : 3
        precondition(painted(held) && painted(1))
        let closer = point(destination, forward ? "束" : "正")
        source.mouseDragged(with: event(.leftMouseDragged, closer))
        precondition(painted(held) && !painted(1) && point(destination, to) == end)
        source.mouseDragged(with: event(.leftMouseDragged, end))
        precondition(painted(held) && painted(1))
      }
      source.mouseUp(with: event(.leftMouseUp, end))
      guard source.hasExtendedSelection, source.writeSelection(to: board, types: [.string]),
        board.string(forType: .string) == expected
      else { throw Issue("Unexpected drag text \(String(reflecting: board.string(forType: .string)))") }
      source.clearReplySelection()
      precondition(!runs.contains(where: \.participatesInDrag) && host.accessory.bubble == nil)
    }
    let prefix = "始正文\n• 列表\n\n名称\t数值\t甲\t乙\t丙\t丁\t戊\t己\n速度\t120\t1\t2\t3\t4\t5\t6"
    let text = "\(prefix)\n\n备注\t单位\n帧率\tHz\n\n结束"
    try drag(first, "始", last, "正", text)
    try drag(last, "正", first, "始", text)
    try drag(runs[2], "度", last, "正", "度\t120\t1\t2\t3\t4\t5\t6\n\n备注\t单位\n帧率\tHz\n\n结束")
    try drag(runs[3], "位", first, "始", "\(prefix)\n\n备注\t单")
    precondition(!window.isVisible)
    print("PASS forward/reverse selection across prose, lists, compact and wrapping tables with TSV copy")
  }

  @MainActor static func checkDrag(output: URL) async throws {
    let chat = Chat(.codex, Session(id: "demo", title: "测试", cwd: output.path), output.path)
    chat.ready = true
    chat.opened = true
    chat.historyReady = true
    let middle = String(repeating: "长回复也能连续选择。", count: 16)
    let answer = "第一段文字\n\n第二段 **加粗** 😢\n\n\(middle)\n\n## 小标题\n> 第四段文字\n>\n> **引用** `code`\n- 列表\n第五段文字\n\n~~~\nlet i = 1\n~~~\n\n下一节"
    chat.lines = [Line(id: "old/a", kind: .agent, text: "上一条回复"),
      Line(id: "t/a", kind: .agent, text: answer)]
    let host = NSHostingView(rootView: Conversation(chat: chat, collapsed: false, meter: Meter())
      .background(Color(nsColor: .textBackgroundColor)))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 740),
      styleMask: .borderless, backing: .buffered, defer: false)
    window.contentView = host
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.orderFront(nil)
    defer { chat.close(); window.orderOut(nil) }
    try await Task.sleep(for: .milliseconds(350))
    host.layoutSubtreeIfNeeded()
    func find(_ node: NSView) -> [SelectionView] {
      if let view = node as? SelectionView { return [view] }
      return node.subviews.flatMap { find($0) }
    }
    let views = find(host)
    let first = views.first { $0.string == "第一段文字" }!
    let last = views.first { $0.string == "第五段文字" }!
    let feed = first.enclosingScrollView as! FeedScroll
    let runs = feed.selectionNeighbors(of: first)
    precondition(runs.count == 7 && runs.first === first && runs.last === last)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    func point(_ view: SelectionView, _ offset: Int) -> NSPoint {
      let rect = view.layoutManager!.boundingRect(forGlyphRange: NSRange(location: offset, length: 1),
        in: view.textContainer!)
      return view.convert(NSPoint(x: rect.minX + view.textContainerOrigin.x + 1,
        y: rect.midY + view.textContainerOrigin.y), to: nil)
    }
    func send(_ type: NSEvent.EventType, _ point: NSPoint) {
      window.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
    }
    let a = point(first, 1), b = point(last, 3)
    let wrapper = feed.superview as! FeedContainer
    let margin = feed.convert(NSPoint(x: 16, y: feed.bounds.midY), to: nil)
    let gap = first.convert(NSPoint(x: 25, y: first.bounds.maxY + 4), to: nil)
    func checkDismissal(_ end: NSPoint, via action: () -> Void) {
      send(.leftMouseDown, a)
      send(.leftMouseDragged, end)
      send(.leftMouseUp, end)
      precondition(first.selectedRange().length > 0 && wrapper.accessory.bubble != nil)
      action()
      precondition(first.selectedRange().length == 0 && wrapper.accessory.bubble == nil)
      precondition(!first.hasExtendedSelection && !runs[1].participatesInDrag)
      precondition(runs[1].layoutManager!.temporaryAttribute(.backgroundColor,
        atCharacterIndex: 0, effectiveRange: nil) == nil)
    }
    for end in [point(first, 4), b] {
      for blank in [margin, gap] {
        checkDismissal(end) {
          send(.leftMouseDown, blank)
          send(.leftMouseUp, blank)
        }
      }
      checkDismissal(end) {
        window.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
          context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
          isARepeat: false, keyCode: 53)!)
      }
      checkDismissal(end) { precondition(MessageView.focus(chat, in: host)) }
    }
    precondition(chat.draft.isEmpty)
    print("PASS single and multi-paragraph selection dismissal on blank space, Escape and composer focus")
    let expected = "一段文字\n\n第二段 加粗 😢\n\n\(middle)\n\n小标题\n第四段文字\n\n引用 code\n• 列表\n第五段"
    for (source, from, to) in [(first, a, b), (last, b, a)] {
      send(.leftMouseDown, from)
      send(.leftMouseDragged, to)
      precondition(runs[1].layoutManager!.temporaryAttribute(.backgroundColor,
        atCharacterIndex: 0, effectiveRange: nil) != nil)
      send(.leftMouseDragged, from)
      precondition(runs[1].layoutManager!.temporaryAttribute(.backgroundColor,
        atCharacterIndex: 0, effectiveRange: nil) == nil)
      send(.leftMouseDragged, to)
      send(.leftMouseUp, to)
      precondition(window.firstResponder === source)
      precondition(source.writeSelection(to: board, types: [.string]))
      precondition(board.string(forType: .string) == expected)
      if source === first {
        let image = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: image)
        try image.representation(using: .png, properties: [:])!.write(
          to: output.appendingPathComponent("drag.png"))
        window.makeFirstResponder(nil)
        precondition(runs[1].layoutManager!.temporaryAttribute(.backgroundColor,
          atCharacterIndex: 0, effectiveRange: nil) == nil)
      } else {
        source.quoteSelection()
        precondition(source.selectedRange().length == 0 && !source.hasExtendedSelection
          && wrapper.accessory.bubble == nil)
        precondition(chat.draft == "> " + expected.replacingOccurrences(of: "\n", with: "\n> ") + "\n\n")
      }
    }
    print("PASS forward/reverse multi-paragraph selection, copy and quote across reply slices")
    try await checkComposerLayout(chat, in: window)
  }

  @MainActor static func checkComposerLayout(_ chat: Chat, in window: NSWindow) async throws {
    guard let content = window.contentView, MessageView.focus(chat, in: content),
      let editor = window.firstResponder as? MessageView
    else { throw Issue("Missing composer") }
    func replace(_ text: String) async throws -> NSRect {
      editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
      try await Task.sleep(for: .milliseconds(180))
      precondition(window.firstResponder === editor && chat.draft == text)
      precondition(editor.selectedRange() == NSRange(location: text.utf16.count, length: 0))
      return editor.visibleRect
    }
    let compact = try await replace("短消息")
    let wrapped = try await replace(String(repeating: "长消息自动折行", count: 16))
    precondition(wrapped.width > compact.width + 100 && wrapped.height > compact.height)
    let long = try await replace((1...12).map { "第\($0)行" }.joined(separator: "\n"))
    precondition(long.width == wrapped.width && abs(long.height * 2 - editor.bounds.height) < 1)
    precondition(abs(long.maxY - editor.bounds.maxY) < 1)
    let restored = try await replace("短消息")
    precondition(restored.size == compact.size)
    print("PASS full-width wrapped drafts, six visible rows and focus across layout changes")
  }

  static func replyLinks(in directory: URL) throws {
    let project = directory.appendingPathComponent("link tests", isDirectory: true)
    let fs = FileManager.default
    try fs.createDirectory(at: project, withIntermediateDirectories: true)
    let root = project.resolvingSymlinksInPath()
    let swift = root.appendingPathComponent("Reply.swift")
    let literal = root.appendingPathComponent("Reply.swift:3")
    let hash = root.appendingPathComponent("Reply.swift#L2")
    let spaces = root.appendingPathComponent("A B.swift")
    let makefile = root.appendingPathComponent("Makefile")
    let binary = root.appendingPathComponent("raw.bin")
    let outside = directory.appendingPathComponent("other.swift")
    for file in [swift, literal, hash, spaces, makefile, binary, outside,
      root.appendingPathComponent("javascript")] { try Data().write(to: file) }
    try fs.createSymbolicLink(at: root.appendingPathComponent("alias.swift"), withDestinationURL: outside)
    let linkedFolder = root.appendingPathComponent("linked", isDirectory: true)
    try fs.createSymbolicLink(at: linkedFolder, withDestinationURL: root)
    precondition(ProjectReader.canBrowse(root, root: root) && ProjectReader.canBrowse(spaces, root: root))
    for rejected in [outside, root.appendingPathComponent("alias.swift"), linkedFolder,
      linkedFolder.appendingPathComponent("Reply.swift"), root.appendingPathComponent("missing")] {
      precondition(!ProjectReader.canBrowse(rejected, root: root))
    }
    func reveal(_ input: String, _ expected: URL) {
      guard let url = URL(string: input), case .reveal(let file)? = ReplyLink(url, project: root.path),
        file.path == expected.path else { preconditionFailure("wrong Finder target for " + input) }
    }
    let package = root.appendingPathComponent("Example.app", isDirectory: true)
    try fs.createDirectory(at: package, withIntermediateDirectories: true)
    reveal("Example.app", package)
    let escape = root.appendingPathComponent("other-folder", isDirectory: true)
    try fs.createSymbolicLink(at: escape, withDestinationURL: directory)
    for input in ["other-folder", "../", "file://example.org" + root.path, "missing-folder/"] {
      precondition(ReplyLink(URL(string: input)!, project: root.path) == nil)
    }
    precondition(ProjectReader.local(".", root: root) == nil)
    let picture = root.appendingPathComponent("A B.PNG")
    try Data().write(to: picture)
    for url in [picture, URL(string: "./A%20B.PNG")!, URL(string: picture.absoluteString + ":18")!] {
      precondition(ReplyLink(url, project: root.path) == .image(picture))
    }
    let alias = root.appendingPathComponent("outside.png")
    try fs.createSymbolicLink(at: alias, withDestinationURL: outside)
    precondition(ReplyLink(alias, project: root.path) == nil)
    let web = URL(string: "https://example.org/example.png")!
    precondition(ReplyLink(web, project: root.path) == .external(web))
    func source(_ input: String, _ file: URL, _ line: Int? = nil, _ column: Int? = nil) {
      let doc = ReplyDocument(file: file, root: root, format: .source, line: line, column: column)
      precondition(ReplyLink(URL(string: input)!, project: root.path) == .document(doc),
        "wrong source target for " + input)
    }
    source("Reply.swift", swift)
    source("Reply.swift:12:5", swift, 12, 5)
    source("./Reply.swift#L23", swift, 23)
    source("Reply.swift#L12C5", swift, 12, 5)
    source("Reply.swift#L12-L19", swift, 12)
    source("Reply.swift#L12C5-L14C3", swift, 12, 5)
    source("./A%20B.swift:8", spaces, 8)
    source(spaces.absoluteString + ":15:2", spaces, 15, 2)
    source("Makefile:2", makefile, 2)
    source("Reply.swift#section", swift)
    source("Reply.swift:0:5", swift)
    source("Reply.swift#L9999999999999999999999", swift)
    reveal("Reply.swift:3", literal)
    reveal("Reply.swift%23L2", hash)
    reveal("raw.bin:18", binary)
    let remote = swift.absoluteString.replacingOccurrences(of: "file://", with: "file://example.org")
    for input in ["../other.swift:4", "%2e%2e/other.swift#L3", "alias.swift:5", "missing.md",
      "./Reply.swift:line", "./Reply.swift%00:2", "foo:1", remote, "//example.org/Reply.swift",
      "custom://launch", "javascript:alert(1)", "javascript:1", "Reply.swift://launch:1"] {
      precondition(ReplyLink(URL(string: input)!, project: root.path) == nil)
    }
    precondition(ReplyLink(swift, project: nil) == nil)
    for input in ["https://example.org/a.swift:12", "http://localhost:3000", "mailto:a@example.org"] {
      let link = URL(string: input)!
      precondition(ReplyLink(link, project: nil) == .external(link))
    }
    print("PASS source positions, literal names, Finder fallback, project containment and web URLs")
  }

  @MainActor static func copyLinks() {
    let view = SelectableRun.makeTextView()
    let link = "[文件](https://example.org/Reply.swift#L2)"
    let rich = ReplyTypography.prose("前🙂 \(link) $x$\u{2009}后")
    let label = (rich.string as NSString).range(of: "文件")
    precondition(rich.string.contains("\u{FFFC}\u{2009}文件"))
    func copy(_ range: NSRange, _ expected: String) {
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      view.setSelectedRange(range)
      precondition(view.writeSelection(to: board, types: [.string]))
      precondition(board.string(forType: .string) == expected && view.quotedText(in: range) == expected)
    }
    view.textStorage!.setAttributedString(rich)
    copy(NSRange(location: 0, length: rich.length), "前🙂 文件 $x$\u{2009}后")
    copy(NSRange(location: label.location - 1, length: label.length + 1), "文件")
    let literal = ReplyTypography.plain("原文\u{FFFC}\u{2009}保留")
    view.textStorage!.setAttributedString(literal)
    copy(NSRange(location: 0, length: literal.length), literal.string)
    let table = ReplyTypography.table([["名称", "公式"], [link, "$x$"]], [.leading, .leading])
    view.isTable = true
    view.textStorage!.setAttributedString(table.text)
    copy(NSRange(location: 0, length: table.text.length), "名称\t公式\n文件\t$x$")
    print("PASS link decoration stays out of text and table selections, retaining TeX and literal spacing")
  }

  @MainActor static func checkCodeSelection() {
    let view = SelectableRun.makeTextView()
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let prefix = "print(\"👨‍💻\", obj."
    for (name, offset) in [("value_1", 2), ("数据_A", 3), ("变量val2_名", 3), ("Δx_2", 1),
      ("caféIdent", 1), ("cafe\u{301}Ident", 4), ("𐐀x", 2)]
    {
      view.isCode = true
      view.textStorage!.setAttributedString(NSAttributedString(string: prefix + name + ".field)"))
      let word = view.selectionRange(
        forProposedRange: NSRange(location: prefix.utf16.count + offset, length: 0),
        granularity: .selectByWord)
      precondition(word == NSRange(location: prefix.utf16.count, length: name.utf16.count))
      view.setSelectedRange(word)
      precondition(view.writeSelection(to: board, types: [.string]))
      precondition(board.string(forType: .string)?.utf8.elementsEqual(name.utf8) == true)
    }
    for token in ["👨‍💻", "\"", ".", ")"] {
      let at = (view.string as NSString).range(of: token)
      let proposal = NSRange(location: at.location, length: 0)
      view.isCode = false
      let standard = view.selectionRange(forProposedRange: proposal, granularity: .selectByWord)
      view.isCode = true
      precondition(view.selectionRange(forProposedRange: proposal, granularity: .selectByWord) == standard)
    }
    print("PASS double-click and copy Unicode identifiers, preserving native emoji and punctuation selection")
  }

  @MainActor static func formulas() {
    let math = #"$E = mc^2$"#, quadratic = #"$$\frac{-b \pm \sqrt{b^2 - 4ac}}{2a}$$"#
    let inline = #"先看 $E = mc^2$，再看 \(\alpha_i + \beta^2\)。"#
    let spans = Formula.spans(inline)
    precondition(spans.count == 2 && spans.allSatisfy { $0.closed && !$0.display })
    precondition(Formula.spans(#"价格 $5 到 $10，转义 \$x\$，`$a$`"#).isEmpty)
    precondition(Formula.spans(#"```$a$``` 和 $x$"#).count == 1)
    precondition(Formula.spans(#"[link](https://example.org/?q=$x$)"#).isEmpty)
    let priced = #"价格$5，公式$x^2$一共有两项。"#
    precondition(ReplyTypography.prose(priced).string == "价格$5，公式\u{FFFC}一共有两项。")
    for (source, expected) in [
      (priced, "x^2"), (#"预算$5或$10，计算$x+y$"#, "x+y"),
      (#"Price $12.50 and \(\alpha\)."#, #"\alpha"#),
      (#"$5 or $10 \[\frac{a}{b}\]"#, #"\frac{a}{b}"#),
      (#"价格$5，[链接](https://example.org/?q=$x$)，再看$y$"#, "y"),
      (#"Total $1,234.50, formula:$x$."#, "x"),
      (#"未配对 ` 与 ``$hidden$``，$x$①"#, "x"),
      (#"$x$两边同乘，`$y$` 是代码"#, "x"),
      (#"$5!$是阶乘"#, "5!"), (#"$2,xy$是数对"#, "2,xy"), (#"$2:ab$是比例"#, "2:ab"),
      (#"$2,3$"#, "2,3"), (#"$2，3$"#, "2，3"), (#"$2\pi$"#, #"2\pi"#),
    ] {
      let matches = Formula.spans(source)
      precondition(matches.map(\.body) == [expected] && matches[0].closed && Formula.parse(expected) != nil)
    }
    precondition(Formula.spans(#"价格$５到$１０，$5-$10，`$x$`"#).isEmpty)
    precondition(Formula.block(["$$x =", "2$$"], at: 0)?.raw == "$$x =\n2$$")
    let start = String(repeating: "A", count: 500) + "\n1\n2\n3\n"
    for (open, close) in [("$$", "$$"), ("\\[", "\\]")] {
      let source = open + "\nx = 1 +\n\n2\n" + close
      var slices = ReplySlices()
      _ = slices.render(start + open + "\nx = 1 +\n\n2")
      let pieces = slices.render(start + source + "\n\n尾部")
      precondition(pieces.count == 2 && pieces[0].contains(source))
    }
    let raw = #"$$\begin{pmatrix}a & b \\ c & d\end{pmatrix}$$"#
    let block = "\\[\n\\frac{1}{n} \\sum_{i=1}^{n} x_i\n\\]"
    let parts = ReplyMarkdown.parse("普通段落\n" + block + "\n" + raw)
    guard parts.count == 3, case .formula(let expression) = parts[1], expression == block,
      case .formula(let matrix) = parts[2], matrix == raw else { preconditionFailure() }
    precondition(ReplyMarkdown.cells("| $|x|$ | `a|b` |") == ["$|x|$", "`a|b`"])
    precondition(ReplyMarkdown.cells("|$5.50|$x^2$|$2|x|$|") == ["$5.50", "$x^2$", "$2|x|$"])
    for literal in ["`", "` ``a|b``", "``a|b`` `"] {
      let row = "| \(literal) | $|x|$ |"
      let table = ReplyMarkdown.parse(row + "\n|---|---|\n|甲|乙|")
      guard table.count == 1, case .table(let rows, _) = table.first,
        rows == [[literal, "$|x|$"], ["甲", "乙"]] else {
        preconditionFailure("Literal backticks changed formula cells")
      }
    }
    for indent in [" \t", " \u{3000}"] {
      let value = start + indent + "$$\r\nx +\r\n\r\n2\r\n$$\r\n\r\n结束"
      var slices = ReplySlices()
      let rendered = slices.render(value).flatMap { ReplyMarkdown.parse($0) }
      let formulas = rendered.compactMap { part -> String? in
        if case .formula(let raw) = part { return raw }
        return nil
      }
      precondition(formulas == ["$$\nx +\n\n2\n$$"])
    }
    // Compare bytes with the Foundation behavior on the current platform.
    // CRCRLF and a combining mark after CRLF are not equivalent to a raw LF split.
    for text in ["", "\n\n", "A\r\r\nB", "a\r\n\u{301}b", "A\n\u{301}B",
      "\u{2028}e\u{301}\n\n👩🏽‍💻\r\n说明\u{85}", "源\r文本\n\n尾行"] {
      let expected = text.replacingOccurrences(of: "\r\n", with: "\n")
        .trimmingCharacters(in: .newlines).components(separatedBy: "\n")
      let rendered = ReplyMarkdown.parse(text).map { part -> String in
        guard case .line(let line) = part else { preconditionFailure() }
        return line
      }
      precondition(rendered.map { Array($0.utf8) } == expected.map { Array($0.utf8) })
    }
    for marker in ["３.", "١)", "①.", "123456789)"] {
      guard case .list(let item)? = ReplyMarkdown.parse("\t  " + marker + " 项目").first,
        item.marker == marker, item.text == "项目", item.inset == 51 else { preconditionFailure() }
    }
    for (open, close) in [("$$", "$$"), ("\\[", "\\]")] {
      let body = String(repeating: "x +\n", count: 62) + "y"
      let input = open + "\n" + body + "\n" + close
      guard case .formula(let raw)? = ReplyMarkdown.parse("  " + input + "\u{3000}").first,
        raw.utf8.elementsEqual(input.utf8) else { preconditionFailure() }
    }
    for literal in [#"$\unknown{a}$"#, #"\(\frac{2}"#, #"$$\sqrt{a$$"#, #"\[x^"#] {
      precondition(ReplyTypography.prose(literal, live: true).string == literal)
    }
    precondition(ReplyTypography.prose("`" + math + "`").string == math)
    let prefix = ReplyTypography.prose(math, live: true)
    let appended = ReplyTypography.prose(math + " 继续", live: true)
    precondition(prefix.isEqual(to: appended.attributedSubstring(from: NSRange(location: 0, length: prefix.length))))
    precondition(Formula.parse(String(repeating: "{", count: 100)) == nil)
    precondition(Formula.parse(String(repeating: "\\sqrt", count: 100) + "1") == nil)
    precondition(Formula.parse(String(repeating: "x", count: 5000)) == nil)
    for source in [inline, math, quadratic, block, raw, priced] {
      let value = ReplyTypography.prose(source)
      let view = SelectableRun.makeTextView()
      view.textStorage!.setAttributedString(value)
      let range = NSRange(location: 0, length: value.length)
      view.setSelectedRange(range)
      precondition(view.quotedText(in: range) == source)
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      precondition(view.writeSelection(to: board, type: .string))
      precondition(board.string(forType: .string) == source)
      let token = (value.string as NSString).range(of: "\u{FFFC}")
      guard token.location != NSNotFound, let attachment = value.attribute(.attachment, at: token.location,
        effectiveRange: nil) as? NSTextAttachment, let image = attachment.image,
        let data = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: data)
      else { preconditionFailure("missing equation ink for " + source) }
      var painted = 0
      for y in 0..<bitmap.pixelsHigh {
        for x in 0..<bitmap.pixelsWide where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.25 {
          painted += 1
        }
      }
      precondition(painted > 15 && attachment.bounds.height > 12)
      if source == quadratic { precondition(attachment.bounds.height > 33) }
    }
    print("PASS native inline and display math, matrix, incomplete source, ink, selection and TeX copy")
  }

  static func checkQuotes() {
    let source = "正文\r\n> **第一段**\r\n> 续行\r\n>\r\n  >\t第二段\r\n> \r\n结束"
    let parts = ReplyMarkdown.parse(source)
    guard parts.count == 3, case .line("正文") = parts[0],
      case .quote("**第一段**\n续行\n\n第二段") = parts[1], case .line("结束") = parts[2]
    else { preconditionFailure("quote boundaries") }
    let separate = ReplyMarkdown.parse(">甲\n\n> 乙\na > b")
    guard separate.count == 4, case .quote("甲") = separate[0], case .line("") = separate[1],
      case .quote("乙") = separate[2], case .line("a > b") = separate[3]
    else { preconditionFailure("separate quotes") }
    precondition(ReplyMarkdown.parse(">\n> ").isEmpty)
    var slices = ReplySlices()
    let long = String(repeating: "流式输出", count: 48)
    for suffix in [">", "> ", "> 继续"] {
      let pieces = slices.render("> " + long + "\n>\n" + suffix)
      let blocks = pieces.flatMap { ReplyMarkdown.parse($0) }
      guard blocks.count == 1, case .quote(let text) = blocks[0],
        text == long + (suffix == "> 继续" ? "\n\n继续" : "") else { preconditionFailure() }
    }
  }

  static func checkParagraphs() {
    for n in [0, 1, 255, 256, 257, 4351, 4352, 4353, 8447, 8448] {
      let prefix = String(repeating: "文", count: n / 3) + String(repeating: "x", count: n % 3)
      precondition(!ReplyTypography.needsInlineParsing(prefix + "\0🙂"))
      for marker in "$*_`[~<&\\" {
        precondition(ReplyTypography.needsInlineParsing(prefix + String(marker) + "🙂"))
      }
    }
    let paragraph = "正在回复。" + (0..<(functional ? 128 : 1600)).map { "继续\($0)🙂 " }.joined()
    for input in [paragraph, String(repeating: "正文🙂", count: functional ? 512 : 13_000), " 1234567890. text", "e\u{301}"] {
      for wrapped in [input, "\r\n" + input + "\u{2028}"] {
        let parts = ReplyMarkdown.parse(wrapped)
        guard parts.count == 1, case .line(let line) = parts[0] else { preconditionFailure() }
        precondition(line.utf8.elementsEqual(input.utf8))
      }
      precondition(ImageReference.parse(input) == nil)
    }
    guard case .list(let ordered)? = ReplyMarkdown.parse(" 123456789. text").first,
      case .list(let task)? = ReplyMarkdown.parse("- [x] 任务").first else { preconditionFailure() }
    precondition(ordered.marker == "123456789." && ordered.text == "text" && task.task == true)
    for whitespace in ["", " ", "\t", "\u{3000}"] {
      let ref = ImageReference.parse(whitespace + "![图](<a b.png>)  ")
      precondition(ref?.alt == "图" && ref?.path == "a b.png")
    }
    for mixed in ["![图](preview.png) [下载](original.png)", "![甲](a.png) ![乙](b.png)",
      "![图](<a.png>) [打开](<b.png>)", "![图](a.png) 文字(2025)", "![图](broken(.png)"] {
      precondition(ImageReference.parse(mixed) == nil)
    }
    precondition(ImageReference.parse("![图](图(1).png)")?.path == "图(1).png")
    precondition(ImageReference.parse("![图](<图) 1.png>)")?.path == "图) 1.png")
    precondition(ImageReference.parse("![图](图\\)1.png)")?.path == "图)1.png")
    print("PASS standalone images preserve captions, adjacent links and parentheses")
    let table = [
      "| 表达式 | 结果 |", "| --- | --- |", "| ``a|b`` | 1 |", "| ``a`|b`` | 2 |",
      "| a` | 3 |", "| a\\|b | 4 |", "| a\\` | 5 |",
    ].joined(separator: "\n")
    guard case let .table(rows, _)? = ReplyMarkdown.parse(table).first else { preconditionFailure() }
    precondition(rows == [["表达式", "结果"], ["``a|b``", "1"], ["``a`|b``", "2"],
      ["a`", "3"], ["a|b", "4"], ["a\\`", "5"]])
    let longPipeLine = String(repeating: "正文🙂含 `标签` 和 | 原文。", count: 2_000)
    let token = "https://example.org/" + String(repeating: "longtoken", count: 12_000)
    for pendingRule in ["普通后续", "普通 - | 后续", "| --- | 示例 |", "| --- :"] {
      let source = longPipeLine + "\n" + pendingRule
      let plain = ReplyMarkdown.parse(source)
      guard plain.count == 2, case .line(let first) = plain[0], case .line(let second) = plain[1]
      else { preconditionFailure("prose with pipes was parsed as a table") }
      precondition(first.utf8.elementsEqual(longPipeLine.utf8) && second == pendingRule)
    }
    let longHeader = "  | " + token + " | 表头 |\r\n  | :--- | ---: |\r\n | `a|b` | 内容 |"
    guard case .table(let longRows, let alignment)? = ReplyMarkdown.parse(longHeader).first,
      alignment.count == 2, case .leading = alignment[0], case .trailing = alignment[1]
    else { preconditionFailure("long header did not form a table") }
    precondition(longRows == [[token, "表头"], ["`a|b`", "内容"]])
    print("PASS table delimiters with matched, unmatched and escaped inline backticks")
    print("PASS long paragraph, list marker limit, boundary newlines and image references")
  }

  @MainActor static func preparedParagraph(in window: NSWindow) async throws {
    let width: CGFloat = 520
    let sample = String(repeating: "中文 👩‍💻 Résumé سلام 123个PNG", count: 128)
    func wait(_ cache: ParagraphBuffer, _ text: String) async throws {
      cache.prepare(text)
      for _ in 0..<1000 {
        if cache.preparedLength == text.utf16.count { return }
        try await Task.sleep(for: .milliseconds(2))
      }
      preconditionFailure("paragraph did not become ready")
    }
    let buffer = ParagraphBuffer(item: "a", width: width)
    var text = ""
    for _ in 0..<3 {
      text += sample
      try await wait(buffer, text)
    }
    text += "未预排的末尾🙂"
    let value = ReplyTypography.prose(text, live: true, width: width)
    let run = SelectableRun(value: value, appending: true, buffer: buffer)
    let host = NSHostingView(rootView: run.frame(width: width).fixedSize(horizontal: false, vertical: true))
    window.contentView = host
    try await Task.sleep(for: .milliseconds(16))
    host.layoutSubtreeIfNeeded()
    func find(_ v: NSView) -> SelectionView? {
      if let text = v as? SelectionView { return text }
      for child in v.subviews { if let result = find(child) { return result } }
      return nil
    }
    let actual = find(host)!
    precondition(actual.usedPreparedStorage && actual.string.utf8.elementsEqual(text.utf8))
    precondition(buffer.take(value, coordinator: .init()) == nil)
    let regular = SelectableRun.makeTextView()
    regular.textStorage!.setAttributedString(value)
    MixedScriptSpacing.apply(to: regular.textStorage!)
    for w in [width, 348, 800] {
      func positions(_ view: SelectionView) -> [NSRect] {
        let container = view.textContainer!, manager = view.layoutManager!
        container.containerSize = CGSize(width: w, height: CGFloat.greatestFiniteMagnitude)
        manager.ensureLayout(for: container)
        var result = [manager.usedRect(for: container)]
        manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) {
          _, rect, _, range, _ in
          result.append(rect)
          result.append(manager.boundingRect(forGlyphRange: range, in: container))
        }
        return result
      }
      precondition(positions(actual) == positions(regular))
    }
    let token = "未预排的末尾🙂"
    let range = (text as NSString).range(of: token)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    actual.setSelectedRange(range)
    precondition(actual.writeSelection(to: board, types: actual.writablePasteboardTypes))
    precondition(board.string(forType: .string) == token && actual.quotedText(in: range) == token)
    let stale = ParagraphBuffer(item: "b", width: width)
    try await wait(stale, sample)
    precondition(stale.take(ReplyTypography.plain("更正" + text), coordinator: .init()) == nil)
    let inFlight = ParagraphBuffer(item: "in-flight", width: width)
    inFlight.prepare(text)
    inFlight.cancel()
    let paused = ParagraphBuffer(item: "paused", width: width)
    try await wait(paused, sample)
    paused.prepare(sample + "剩余")
    let suffix = sample + "剩余几个字🙂"
    try await wait(paused, suffix)
    let exact = ReplyTypography.plain(suffix, width: width)
    let coordinator = SelectableRun.Coordinator()
    let ready = paused.take(exact, coordinator: coordinator)
    precondition(ready?.string == suffix && coordinator.source === exact)
    let styled = ParagraphBuffer(item: "styled", width: width)
    try await wait(styled, sample)
    let changed = NSMutableAttributedString(attributedString: ReplyTypography.plain(sample))
    changed.addAttribute(.foregroundColor, value: NSColor.red, range: NSRange(location: 0, length: 1))
    precondition(styled.take(changed, coordinator: .init()) == nil)
    let rewritten = ParagraphBuffer(item: "rewritten", width: width)
    try await wait(rewritten, sample)
    let replacement = "更" + sample.dropFirst()
    precondition(rewritten.take(ReplyTypography.plain(replacement), coordinator: .init()) == nil)
    for suffix in ["", "继续"] {
      let original = sample + "a\u{340}"
      let correction = sample + "a\u{300}" + suffix
      let exact = ParagraphBuffer(item: "combining", width: width)
      try await wait(exact, original)
      precondition(exact.take(ReplyTypography.plain(correction), coordinator: .init()) == nil)
    }
    let resumed = ParagraphBuffer(item: "resumed", width: width)
    try await wait(resumed, sample)
    resumed.prepare(suffix)
    let large = suffix + sample
    try await wait(resumed, large)
    let cancelled = ParagraphBuffer(item: "c", width: width)
    try await wait(cancelled, sample)
    cancelled.prepare(suffix)
    cancelled.cancel()
    try await Task.sleep(for: .milliseconds(200))
    precondition(inFlight.take(value, coordinator: .init()) == nil)
    precondition(cancelled.preparedLength == 0 && resumed.preparedLength == large.utf16.count)
    precondition(cancelled.take(ReplyTypography.plain(suffix), coordinator: .init()) == nil)
    print("PASS quiet suffix preparation, larger batch supersession and cancellation")
    print("PASS paragraph handoff, fresh layout equivalence, width changes, copy, correction and cancellation")
  }

  @MainActor static func outgoingBubbles(in window: NSWindow) async throws {
    let sample = String(repeating: "已导出3个PNG文件。", count: 48)
    let line = Line(id: "q", kind: .user, text: sample)
    let host = NSHostingView(rootView: Bubble(row: line, width: 480).frame(width: 480)
      .fixedSize(horizontal: false, vertical: true))
    window.contentView = host
    try await Task.sleep(for: .milliseconds(50))
    host.layoutSubtreeIfNeeded()
    func find(_ node: NSView) -> SelectionView? {
      if let view = node as? SelectionView { return view }
      return node.subviews.lazy.compactMap(find).first
    }
    guard let view = find(host), let store = view.textStorage else { preconditionFailure("Missing long bubble") }
    precondition(store.string.utf8.elementsEqual(sample.utf8))
    precondition(store.attribute(.tracking, at: 2, effectiveRange: nil) != nil)
    precondition(store.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .white)
    precondition(view.frame.width <= 480 - 42 - 24 && view.frame.height > 150)
    print("PASS long outgoing message wraps within its bubble, retaining text, color and spacing")

    let short = Line(id: "short", kind: .user, text: "cool")
    let compact = NSHostingView(rootView: Bubble(row: short, width: 480).frame(width: 480)
      .fixedSize(horizontal: false, vertical: true))
    window.contentView = compact
    try await Task.sleep(for: .milliseconds(50))
    compact.layoutSubtreeIfNeeded()
    guard let text = find(compact), text.frame.width < 80, window.makeFirstResponder(text)
    else { preconditionFailure("Short message lost its compact selectable text") }
    text.setSelectedRange(NSRange(location: 1, length: 2))
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    precondition(text.writeSelection(to: board, type: .string) && board.string(forType: .string) == "oo")
    // Check rendered selection, since AppKit may substitute an inactive tint.
    let bitmap = text.bitmapImageRepForCachingDisplay(in: text.bounds)!
    text.cacheDisplay(in: text.bounds, to: bitmap)
    var navy = 0, paleBlue = 0
    for y in 0..<bitmap.pixelsHigh {
      for x in 0..<bitmap.pixelsWide {
        guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
        if c.alphaComponent > 0.9 && c.redComponent < 0.15 && c.greenComponent < 0.3
          && (0.3...0.55).contains(c.blueComponent) { navy += 1 }
        if c.alphaComponent > 0.9 && (0.70...0.82).contains(c.redComponent)
          && c.greenComponent > 0.8 && c.blueComponent > 0.95 { paleBlue += 1 }
      }
    }
    precondition(navy > 3 && paleBlue > 12, "Expected dark lettering on a light blue selection")
    print("PASS compact sent message with high-contrast selection and exact copy")
  }

  @MainActor static func liveParagraph(in window: NSWindow) async throws {
    let prefix = String(repeating: "长段落🙂 ", count: 120)
    precondition(ReplyTypography.prose(prefix, live: true).isEqual(to: ReplyTypography.prose(prefix)))
    func reply(_ text: String) -> some View {
      RichReply(text: text, streaming: true).frame(width: 520).fixedSize(horizontal: false, vertical: true)
    }
    let host = NSHostingView(rootView: reply(prefix))
    window.contentView = host
    func run(in view: NSView) -> SelectionView? {
      if let text = view as? SelectionView { return text }
      for child in view.subviews {
        if let text = run(in: child) { return text }
      }
      return nil
    }
    func render(_ source: String) async throws -> SelectionView {
      host.rootView = reply(source)
      try await Task.sleep(for: .milliseconds(16))
      host.layoutSubtreeIfNeeded()
      let actual = run(in: host)!
      precondition(actual.string.utf8.elementsEqual(ReplyTypography.prose(source).string.utf8))
      return actual
    }
    // Append across both script boundaries, then turn a digit into a keycap.
    for tail in ["第", "第3", "第3个PNG", "第3个PNG文件", "第1", "第1️⃣", "第1️⃣次", "第e", "第e\u{301}次"] {
      let fresh = NSMutableAttributedString(attributedString: ReplyTypography.prose(prefix + tail))
      MixedScriptSpacing.apply(to: fresh)
      let view = try await render(prefix + tail)
      for i in prefix.utf16.count..<fresh.length {
        let actual = view.textStorage!.attribute(.tracking, at: i, effectiveRange: nil) as? NSNumber
        let expected = fresh.attribute(.tracking, at: i, effectiveRange: nil) as? NSNumber
        precondition(abs((actual?.doubleValue ?? 0) - (expected?.doubleValue ?? 0)) < 0.001,
          "incremental tracking mismatch at \(i) for \(tail): \(String(describing: actual)) vs \(String(describing: expected))")
      }
    }
    let live = try await render(prefix + "**important")
    let updated = try await render(prefix + "**important** 后续🙂")
    precondition(updated === live)
    let font = updated.textStorage!.attribute(.font, at: prefix.utf16.count, effectiveRange: nil) as! NSFont
    precondition(NSFontManager.shared.traits(of: font).contains(.boldFontMask))
    let linked = try await render(prefix + "**important** 后续🙂 [链接](https://example.org)")
    let link = (linked.string as NSString).range(of: "链接")
    precondition(linked.textStorage!.attribute(.link, at: link.location, effectiveRange: nil) != nil)
    let revised = try await render(prefix + "important 已更正")
    let regular = revised.textStorage!.attribute(.font, at: prefix.utf16.count, effectiveRange: nil) as! NSFont
    precondition(revised === live && !NSFontManager.shared.traits(of: regular).contains(.boldFontMask))
    print("PASS live CJK paragraph, emoji, Markdown closure, links and in-place correction")
  }

  @MainActor static func checkInterruptedCode() {
    for fence in ["```", "~~~~"] {
      let buffer = ReplyMarkdown.LiveFence()
      var text = "说明\n```js\nx\n```\n  " + fence + "swift\r\n" + String(repeating: "let a = 1\r\n", count: 900)
      func verify() {
        precondition(buffer.sections(text).elementsEqual(ReplyMarkdown.sections(text), by: SourceText.identical))
      }
      verify()
      for delta in ["let s = `a`", "\r", "\n", "e", "\u{301}", "🙂", "\u{2028}", "  ", String(fence.prefix(2))] {
        text += delta
        verify()
      }
      precondition(buffer.fullScans == 1)
      text += String(fence.dropFirst(2)) + "  "
      verify()
      // An apparent closer can become literal again, then receive a server edit.
      text += "more"
      verify()
      text = text.replacingOccurrences(of: "e\u{301}", with: "é")
      verify()
      text += "\n" + fence + "\n尾声"
      verify()
      buffer.reset()
      verify()
    }
    let ticks = String(repeating: "`", count: 3)
    let opening = ticks + "sh\r\n  echo OK  \r\n" + ticks + "\r\n  " + ticks + "swift"
    let code = "  let 数据_A = 1  \r\n\tprint(数据_A)\t"
    let board = NSPasteboard.withUniqueName()
    let view = SelectableRun.makeTextView()
    view.isCode = true
    let document = CodeDocument.Coordinator()
    defer { board.releaseGlobally(); document.highlight?.cancel() }
    func check(_ tail: String, streaming: Bool, expected: String, header: String = opening) {
      let source = header + tail
      let parts = ReplyMarkdown.sections(source)
      let first = RichReply.codeParts(parts[1])
      precondition(first == ("sh", "  echo OK  "))
      let end = RichReply.CodeEnd(last: parts.count == 4, streaming: streaming)
      let marker: Character = end == .streaming ? RichReply.openMarker(in: source, tail: parts[3]) : "`"
      let block = RichReply.codeParts(parts[3], end: end, marker: marker)
      precondition(block.name == "swift" && block.body.utf8.elementsEqual(expected.utf8))
      document.update(block.body, closed: end != .streaming, view: view)
      precondition(view.string.utf8.elementsEqual(expected.utf8))
      guard !expected.isEmpty else { return }
      precondition(MessageClipboard.copy(block.body, to: board))
      precondition(board.string(forType: .string)?.utf8.elementsEqual(expected.utf8) == true)
      view.setSelectedRange(NSRange(location: 0, length: expected.utf16.count))
      precondition(view.writeSelection(to: board, types: [.string]))
      precondition(board.string(forType: .string)?.utf8.elementsEqual(expected.utf8) == true)
    }
    let tail = "\r\n" + code + "\r\n"
    check("", streaming: true, expected: "")
    check("", streaming: false, expected: "")
    check(tail, streaming: true, expected: code)
    check(tail, streaming: false, expected: code + "\r\n")
    check(tail + "  ``", streaming: true, expected: code)
    check(tail + "  " + ticks + "\r\n后记", streaming: false, expected: code)
    let tilde = opening.replacingOccurrences(of: "```swift", with: "~~~swift")
    check(tail + "  ~~", streaming: true, expected: code, header: tilde)
    check(tail + ticks, streaming: true, expected: code + "\r\n" + ticks, header: tilde)
    check(tail + "~~~", streaming: false, expected: code, header: tilde)
    check(tail + "~~~", streaming: true, expected: code + "\r\n~~~")
    print("PASS interrupted code retains its final CRLF and excludes the header before and after resume")
  }

  @MainActor static func checkCodeWindow() {
    let view = SelectableRun.makeTextView(), coordinator = CodeDocument.Coordinator()
    view.isCode = true
    view.textContainer?.containerSize = CGSize(width: 2_000_000, height: CGFloat.greatestFiniteMagnitude)
    let manager = view.layoutManager!
    let prefix = String(repeating: "\tlet x = 1 // 测试\r\n", count: 2_000)
    let source = prefix + "let emoji = \"🐈\"\r"
    coordinator.update(String(prefix.prefix(64)), closed: false, view: view, showNumbers: true)
    _ = coordinator.size(in: view)
    coordinator.update(source, closed: false, view: view, showNumbers: true)
    let initial = coordinator.size(in: view)!
    let updated = source + "\n" + String(repeating: "W", count: 160)
    coordinator.update(updated, closed: false, view: view, showNumbers: true)
    let size = coordinator.size(in: view)!
    precondition(size.width > initial.width && size.height == initial.height)
    precondition(view.codeLineStarts.count == 2_002 && view.string.utf8.elementsEqual(updated.utf8))
    view.setFrameSize(size)
    let host = NSView(frame: view.frame)
    host.addSubview(view)
    let top = view.codeLineStarts.last!, pitch = view.codeLineStarts[1]
    let rows = view.indexedRows!
    precondition(rows.starts[rows.at(y: top)] == updated.utf16.count - 160)
    precondition(rows.top(rows.at(character: updated.utf16.count - 1)) == top)
    let rect = NSRect(x: view.codeGutter + 18, y: top, width: 160, height: pitch)
    let bitmap = view.bitmapImageRepForCachingDisplay(in: rect)!
    view.cacheDisplay(in: rect, to: bitmap)
    if !NSWorkspace.shared.isVoiceOverEnabled {
      precondition(manager.firstUnlaidCharacterIndex() < prefix.utf16.count, "jump laid out the entire code block")
    }
    let ink = (0..<bitmap.pixelsHigh).contains { y in
      (0..<bitmap.pixelsWide).contains { x in (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 }
    }
    precondition(ink, "missing code on the last visible line")
    // Native hit testing must agree with the fragment renderer even after
    // a split CRLF and a surrogate pair before the measured line.
    let start = updated.utf16.count - 160
    let glyph = manager.glyphIndexForCharacter(at: start)
    let used = manager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
    precondition(abs(used.minY - top) < 0.5 && abs(size.width - view.codeGutter - 2 - ceil(used.width)) < 1)
    let selection = NSRange(location: start, length: 5)
    view.setSelectedRange(selection)
    coordinator.update(updated, closed: false, view: view, showNumbers: false)
    precondition(coordinator.size(in: view)!.width < size.width && view.selectedRange() == selection)
    coordinator.update("short", closed: false, view: view)
    precondition(coordinator.size(in: view)!.height < initial.height && view.codeLineStarts.isEmpty)
    print("PASS bounded long-code layout, deep drawing, native geometry and streamed CRLF")
  }

  @MainActor static func codeDocuments() async {
    let ticks = String(repeating: "`", count: 3)
    let mixed = "说明\r\n\r\n| A | B |\r\n| --- | --- |\r\n| 1 | 2 |\r\n\r\n"
      + ticks + "swift\r\nlet x = 12\r\n\r\nprint(x)\r\n" + ticks + "\r\n\r\n结束"
    precondition(ReplyMarkdown.sections(mixed) == mixed.components(separatedBy: ticks))
    for input in ["", "测试🐈\(ticks)\n🍎\(ticks)", "a `b` c", "例 ```a|b```"] {
      precondition(ReplyMarkdown.sections(input) == [input])
    }
    for count in 1...7 {
      let run = String(repeating: "`", count: count)
      precondition(ReplyMarkdown.sections(run) == (count < 3 ? [run] : ["", ""]))
    }
    let embedded = "swift\nlet x = \"```\"\n"
    precondition(ReplyMarkdown.sections(ticks + embedded + ticks) == ["", embedded, ""])
    precondition(RichReply.codeParts("swift", end: .streaming) == ("swift", ""))
    precondition(RichReply.codeParts("fallback") == ("代码", "fallback"))
    precondition(RichReply.codeParts("swift\n`").body == "`")
    precondition(RichReply.codeParts("swift\n`\n", end: .streaming).body == "`")
    precondition(RichReply.codeParts("swift\nlet s = `", end: .streaming).body == "let s = `")
    precondition(RichReply.codeParts("swift\n`value`", end: .streaming).body == "`value`")
    for width in [3, 4, 7] {
      let marker = String(repeating: "`", count: width)
      var input = marker + "swift\r\nprint(x)\r\n"
      for ch in "   " + marker {
        input.append(ch)
        let sections = ReplyMarkdown.sections(input)
        let result = RichReply.codeParts(sections[1], end: .init(last: sections.count == 2, streaming: true))
        precondition(result == ("swift", "print(x)"))
      }
    }
    print("PASS stable code while opening and closing indented fences, plus literal backticks")
    var prefix = "", live = ReplySlices(), history = ReplySlices()
    for scalar in mixed.unicodeScalars {
      prefix.unicodeScalars.append(scalar)
      live.appendVerified(prefix)
      precondition(live.pieces.joined().utf8.elementsEqual(prefix.utf8))
    }
    precondition(live.pieces == history.render(mixed))
    precondition(live.pieces.contains { $0.hasPrefix(ticks + "swift\r\n") && $0.contains("print(x)") })

    func view() -> SelectionView {
      let v = SelectableRun.makeTextView()
      v.isCode = true
      v.textContainer?.containerSize = CGSize(width: 2_000_000, height: CGFloat.greatestFiniteMagnitude)
      return v
    }
    let v = view(), coordinator = CodeDocument.Coordinator()
    precondition(coordinator.size(in: v)!.height >= 17)
    let original = String(repeating: "let value = 42 // 原始内容\r\n", count: functional ? 60 : 200)
    coordinator.update(original, closed: true, view: v)
    let pending = coordinator.highlight!
    let size = coordinator.size(in: v)!
    coordinator.update("let é", closed: false, view: v)
    precondition(coordinator.size(in: v)!.width < size.width)
    let corrected = "let e\u{301} = 3\n"
    coordinator.update(corrected, closed: false, view: v)
    await pending.value
    precondition(v.layoutManager!.temporaryAttribute(.foregroundColor, atCharacterIndex: 0,
      effectiveRange: nil) == nil)
    var current = corrected
    for suffix in ["// 🧑", "\u{200D}💻", "\r", "\n", "let i = 1", ""] {
      current += suffix
      coordinator.update(current, closed: false, view: v)
      precondition(v.string.utf8.elementsEqual(current.utf8))
      let fresh = CodeDocument.Coordinator(), reference = view()
      fresh.update(current, closed: false, view: reference)
      precondition(coordinator.size(in: v) == fresh.size(in: reference))
    }
    let unnumbered = coordinator.size(in: v)!
    let selected = NSRange(location: 0, length: 3)
    v.setSelectedRange(selected)
    coordinator.update(current, closed: false, view: v, showNumbers: true)
    let numbered = coordinator.size(in: v)!
    precondition(v.codeLineStarts.count == 3 && v.codeGutter > 12)
    precondition(numbered.width == unnumbered.width + v.codeGutter && numbered.height == unnumbered.height)
    precondition(v.selectedRange() == selected && v.string.utf8.elementsEqual(current.utf8))
    coordinator.update(current, closed: false, view: v)
    precondition(coordinator.size(in: v) == unnumbered && v.codeGutter == 0 && v.codeLineStarts.isEmpty)
    precondition(v.selectedRange() == selected)
    print("PASS toggling line numbers preserves code, height and selection")
    coordinator.update(current, closed: true, view: v)
    await coordinator.highlight!.value
    precondition(v.layoutManager!.temporaryAttribute(.foregroundColor, atCharacterIndex: 0,
      effectiveRange: nil) != nil)
    coordinator.update("", closed: false, view: v)
    precondition(v.string.isEmpty && coordinator.size(in: v)!.width <= 2)
    print("PASS CRLF splits, byte-exact corrections, stable code measurements and syntax cancellation")
  }

  private static func checkTableStream() {
    let stream = ReplyMarkdown.TableStream()
    let heading = "|项目|值|\r\n|:---|---:|\r\n"
    let prefix = heading + String(repeating: "|甲|1|\r\n", count: 2_000)
    func table(_ text: String, changes: Int) -> [[String]] {
      let start = stream.tokenizations
      let parts = ReplyMarkdown.parse(text, stream: stream)
      guard parts.count == 1, case .table(let rows, let columns) = parts[0],
        columns == [.leading, .trailing] else { preconditionFailure("lost streaming table") }
      precondition(stream.tokenizations - start == changes)
      return rows
    }
    let first = table(prefix + "|x|e", changes: 2_003)
    let final = table(prefix + "|x|e\u{301}|", changes: 1)
    precondition(first.last == ["x", "e"] && final.last == ["x", "é"])
    let replaced = table(prefix + "|x|é|", changes: 1)
    precondition(SourceText.identical(replaced.last![1], "é"))
    let batch = table(prefix + "|x|é|\r\n|a\\|b|`c|d`|\n|x|$|y|$|", changes: 2)
    precondition(batch.suffix(2).elementsEqual([["a|b", "`c|d`"], ["x", "$|y|$"]]))
    let edited = heading + "|改|1|\r\n" + String(repeating: "|甲|1|\r\n", count: 1_999)
    precondition(table(edited + "|x|é|\r\n|a\\|b|`c|d`|\n|x|$|y|$|", changes: 1)[1] == ["改", "1"])
    stream.reset()
    let small = heading + "|短|\n"
    precondition(table(small, changes: 3).last == ["短"])
    let malformed = ReplyMarkdown.parse(small + "|a|b|c|", stream: stream)
    guard malformed.count == 2, case .line("|a|b|c|") = malformed.last else { preconditionFailure() }
    precondition(table(small + "|a|b|", changes: 1).last == ["a", "b"])
    print("PASS live table tokenization reuse, batch append, CRLF, source corrections and overflow")
  }

  @MainActor static func checkStreamingTables() {
    let live = ReplyTypography.TableBuffer()
    let columns: [ReplyMarkdown.Column] = [.center, .trailing]
    var rows = [["名称", "数量"], ["第一行", "2"]]
    func render() -> ReplyTypography.Table {
      ReplyTypography.table(rows, columns, streaming: true, buffer: live)
    }
    let view = SelectableRun.makeTextView()
    func copied(_ grid: ReplyTypography.Table) -> String {
      view.tabularRows = grid.tabularRows
      view.textStorage!.setAttributedString(grid.text)
      let box = view.textContainer!, layout = view.layoutManager!
      box.containerSize = CGSize(width: grid.width, height: .greatestFiniteMagnitude)
      layout.ensureLayout(for: box)
      let bounds = layout.boundingRect(forGlyphRange: NSRange(location: 0, length: layout.numberOfGlyphs), in: box)
      precondition(bounds.maxX <= grid.width + 1 && bounds.height > 0)
      return view.quotedText(in: NSRange(location: 0, length: grid.text.length))
    }
    let first = render()
    precondition(render().text === first.text && live.measurements == 4)
    rows[1][1] = "21"
    let changed = render()
    precondition(live.measurements == 5 && copied(changed) == ReplyMarkdown.tsv(rows, columnCount: 2))
    precondition(copied(first) == "名称\t数量\n第一行\t2")
    var widths = Set<CGFloat>()
    for n in 1...14 {
      rows[1][1] = String(repeating: "宽", count: n)
      widths.insert(render().width)
    }
    precondition(widths.count > 1 && widths.count <= 7 && live.measurements == 19)
    rows[1][1] = "2"
    rows += (2..<64).map { ["行\($0)", "\($0)"] }
    let small = render()
    precondition(small.tabularRows == 0 && copied(small) == ReplyMarkdown.tsv(rows, columnCount: 2))
    rows.append(["行64", "64"])
    let large = render()
    precondition(large.tabularRows == 65 && copied(large) == ReplyMarkdown.tsv(rows, columnCount: 2))
    let before = live.measurements
    rows.append(["é", "[详情](https://example.org/" + String(repeating: "path/", count: 32)])
    let open = render()
    rows[65][1] += ")"
    let closed = render()
    precondition(live.measurements == before + 4 && open.width > closed.width && closed.width == large.width)
    precondition(copied(closed).hasSuffix("\né\t详情"))
    let label = (closed.text.string as NSString).range(of: "详情")
    precondition(closed.text.attribute(.link, at: label.location, effectiveRange: nil) != nil)
    rows.append(["末行", "67"])
    let appended = render()
    precondition(live.measurements == before + 6 && copied(appended).hasSuffix("\n末行\t67"))
    let fresh = ReplyTypography.table(rows, columns, streaming: true)
    precondition(appended.width == fresh.width && appended.text.isEqual(to: fresh.text))
    precondition(appended.rowStarts == fresh.rowStarts && appended.rowStarts.count == rows.count)
    let newline = (appended.text.string as NSString).range(of: "\n", options: .backwards)
    precondition(appended.rowStarts.last == NSMaxRange(newline))
    rows[65][0] = "e\u{301}"
    let corrected = render()
    precondition(corrected.text.length == appended.text.length + 1)
    let shifted = ReplyTypography.table(rows, [.leading, .center], streaming: true, buffer: live)
    precondition(!shifted.text.string.hasPrefix("\t") && copied(shifted) == copied(corrected))
    let compact = [["参考对象", "重点学习"], ["Radix", "交互"]]
    let rich = [compact[0], ["[Radix](https://example.org)", "**交互**"]]
    let left: [ReplyMarkdown.Column] = [.leading, .leading]
    for width: CGFloat in [736, 360, 736] {
      let tabbed = ReplyTypography.table(compact, left, width: width)
      let blocks = ReplyTypography.table(rich, left, width: width)
      let streamed = ReplyTypography.table(rich, left, streaming: true, buffer: live, width: width)
      for table in [tabbed, blocks, streamed] {
        precondition(table.width == width && copied(table) == "参考对象\t重点学习\nRadix\t交互")
        let label = (table.text.string as NSString).range(of: "交互")
        let glyph = view.layoutManager!.glyphIndexForCharacter(at: label.location)
        let bounds = view.layoutManager!.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1),
          in: view.textContainer!)
        precondition(abs(bounds.minX - floor(width * 0.4)) <= 1)
        let font = table.text.attribute(.font, at: label.location, effectiveRange: nil) as! NSFont
        precondition(font.pointSize == 14)
        if table.tabularRows == 0 {
          precondition(NSFontManager.shared.traits(of: font).contains(.boldFontMask))
        }
      }
    }
    let empty = ReplyTypography.table([["名称", "值"]] + Array(repeating: ["", "1"], count: 70), left, width: 736)
    precondition(empty.width == 736 && copied(empty).hasSuffix("\n\t1"))
    let sparse = Array(repeating: ["甲"], count: 140)
    let wide = ReplyTypography.table(sparse, Array(repeating: .leading, count: 140),
      streaming: true, buffer: live)
    precondition(wide.text.length == 279 && wide.width == 14_000)
    print("PASS live table measurement reuse, immutable snapshots, width changes, links, TSV and sparse rows")
  }

  @MainActor static func tables(in window: NSWindow, output: URL) async throws {
    let regular = [["项目", "状态", "速度"], ["渲染", "正常", "120"], ["滚动", "正常", "90"]]
    let aligned: [ReplyMarkdown.Column] = [.leading, .center, .trailing]
    let compact = ReplyTypography.table(regular, aligned)
    let simple = ReplyTypography.table(regular, aligned, streaming: true)
    precondition(compact.tabularRows == 3 && compact.width == 300 && simple.tabularRows == 0)
    precondition(ReplyTypography.table(regular, aligned).tabularRows == 3)
    for row in [["空格", "", "3"], ["少一列", "2"], ["第一列", "A\tB", "2"],
      ["第一列", "A\nB", "2"], ["**粗体**", "B", "2"], ["[链接](https://example.org)", "B", "2"],
      ["这列需要更宽的空间", "B", "2"]] {
      precondition(ReplyTypography.table([regular[0], row], aligned).tabularRows == 0)
    }
    let mixed = ReplyTypography.table([
      ["名称", "详情"], ["[链接](https://example.org)", "**加粗**"], ["末行", "代码"],
      [String(repeating: "末格为空也要完整显示", count: 6)]
    ], [.leading, .leading])
    let tabbed = [["名称", "详情"], ["A\tB", "C\u{2028}D"]]
    precondition(ReplyMarkdown.tsv(tabbed, columnCount: 2) == "名称\t详情\nA B\tC D")
    let wrapped = ReplyTypography.table(tabbed, [.leading, .center], streaming: true)
    precondition(!wrapped.text.string.contains("\t") && !wrapped.text.string.contains("\u{2028}"))
    let url = "https://example.org/" + String(repeating: "path/", count: 50)
    let linked = ReplyTypography.table([["标题", "数量"], ["[详情](\(url))", "1"]],
      [.center, .trailing], streaming: true)
    precondition(linked.width == 200)
    let label = (linked.text.string as NSString).range(of: "详情")
    precondition(label.location != NSNotFound)
    precondition(linked.text.attribute(.link, at: label.location, effectiveRange: nil) != nil)
    print("PASS cell separators, visible link widths and two-column TSV")
    let data = (0..<46).map { ["行\($0)", "\($0)", "\($0 * 3)"] }
    let long = ReplyTypography.table(data, aligned)
    let host = NSHostingView(rootView: VStack(alignment: .leading, spacing: 8) {
      ForEach([compact, simple, mixed, long].indices, id: \.self) { i in
        let grid = [compact, simple, mixed, long][i]
        SelectableRun(value: grid.text, tableWidth: grid.width, tabularRows: grid.tabularRows).frame(width: grid.width)
          .fixedSize(horizontal: false, vertical: true).border(Color.secondary.opacity(0.2))
      }
    }.padding(12).background(.white).environment(\.colorScheme, .light))
    host.setFrameSize(host.fittingSize)
    window.setContentSize(host.frame.size)
    window.contentView = host
    try await Task.sleep(for: .milliseconds(150))
    host.layoutSubtreeIfNeeded()
    func views(_ v: NSView) -> [SelectionView] {
      if let text = v as? SelectionView { return [text] }
      return v.subviews.flatMap { views($0) }
    }
    let items = views(host)
    precondition(items.count == 4)
    let table = items.first { $0.string.hasPrefix("项目\n") }!
    func checkCopy(_ view: SelectionView, range: NSRange, expected: String) {
      let board = NSPasteboard.withUniqueName()
      defer { board.releaseGlobally() }
      view.setSelectedRange(range)
      precondition(view.writeSelection(to: board, types: [.string]))
      precondition(board.string(forType: .string) == expected && view.quotedText(in: range) == expected)
    }
    let full = NSRange(location: 0, length: table.string.utf16.count)
    checkCopy(table, range: full, expected: ReplyMarkdown.tsv(regular, columnCount: 3))
    checkCopy(table, range: (table.string as NSString).range(of: "态\n速度\n渲"), expected: "态\t速度\n渲")
    precondition(ReplyMarkdown.tsv([["甲"], ["", "乙"]], columnCount: 3) == "甲\t\t\n\t乙\t")
    precondition(abs(table.frame.height - SelectionView.tableHeight(3)) <= 2)
    let first = simple.text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as! NSParagraphStyle
    let other = ReplyTypography.table(regular, [.trailing, .center, .leading], streaming: true)
    let second = other.text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as! NSParagraphStyle
    precondition(first.alignment == .left && second.alignment == .right)
    let fixed = items.first { $0.tabularRows == 3 }!
    checkCopy(fixed, range: NSRange(location: 0, length: fixed.string.utf16.count),
      expected: ReplyMarkdown.tsv(regular, columnCount: 3))
    checkCopy(fixed, range: (fixed.string as NSString).range(of: "态\t速度\n渲"), expected: "态\t速度\n渲")
    func bounds(_ token: String) -> NSRect {
      let manager = fixed.layoutManager!, box = fixed.textContainer!
      manager.ensureLayout(for: box)
      let range = (fixed.string as NSString).range(of: token)
      return manager.boundingRect(forGlyphRange: manager.glyphRange(forCharacterRange: range,
        actualCharacterRange: nil), in: box)
    }
    precondition(abs(bounds("渲染").minX) <= 1 && abs(bounds("正常").midX - 142) <= 1)
    precondition(abs(bounds("120").maxX - 300) <= 1 && abs(bounds("90").maxX - 300) <= 1)
    let link = (mixed.text.string as NSString).range(of: "链接")
    precondition(mixed.text.attribute(.link, at: link.location, effectiveRange: nil) != nil)
    for view in items {
      let manager = view.layoutManager!, container = view.textContainer!
      manager.ensureLayout(for: container)
      let bounds = manager.boundingRect(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs),
        in: container)
        .offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
      print("grid", view.bounds, "glyph bounds", bounds)
      if view.tabularRows > 0 {
        let last = manager.boundingRect(forGlyphRange: NSRange(location: manager.numberOfGlyphs - 1, length: 1),
          in: container).offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
        precondition(last.minY >= view.bounds.height - SelectionView.rowHeight && last.maxY <= view.bounds.height)
      }
      precondition(bounds.maxY <= view.bounds.height + 1 && bounds.maxX <= view.bounds.width + 1)
    }
    let rect = NSRect(x: 0, y: 0, width: host.bounds.width, height: 480)
    let bitmap = host.bitmapImageRepForCachingDisplay(in: rect)!
    host.cacheDisplay(in: rect, to: bitmap)
    try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent("tables.png"))

    var uneven = data
    uneven[1] = ["", "左", "右"]
    uneven[2] = ["**粗\u{2028}体**", "A\tB", "C\rD"]
    let right = ReplyTypography.table(uneven, [.trailing, .leading, .center])
    let actual = items.first { $0.tabularRows == data.count }!
    actual.textStorage!.setAttributedString(right.text)
    precondition(actual.string.components(separatedBy: .newlines).count == uneven.count)
    checkCopy(actual, range: NSRange(location: 0, length: "\t行0\t0\t0\n\t\t左\t右".utf16.count),
      expected: "行0\t0\t0\n\t左\t右")
    checkCopy(actual, range: (actual.string as NSString).range(of: "\t左\t右"), expected: "\t左\t右")
    // Preserve the >128-cell tabbed layout and check sparse storage growth.
    let dimension = functional ? 64 : 1000
    let header = "|" + String(repeating: "列|", count: dimension)
    let rule = "|" + String(repeating: "-|", count: dimension)
    let sparse = header + "\n" + rule + String(repeating: "\n|x|", count: dimension)
    guard case let .table(rows, cols) = ReplyMarkdown.parse(sparse).first else {
      preconditionFailure("lost sparse table")
    }
    precondition(rows.count == dimension + 1 && cols.count == dimension
      && rows.reduce(0) { $0 + $1.count } == 2 * dimension)
    let grid = ReplyTypography.table(rows, cols)
    precondition(grid.text.length < dimension * 10 && grid.width >= CGFloat(dimension * 100))
    // Jump straight to the bottom of a previously unseen document. Checking
    // all glyphs up front would mask non-contiguous layout errors.
    let rowCount = functional ? 64 : 500
    let large = ReplyTypography.table((0..<rowCount).map { ["第 \($0) 行", "\($0)", "\($0 * 3)"] }, aligned)
    let doc = NSHostingView(rootView: SelectableRun(value: large.text,
      tableWidth: large.width, tabularRows: large.tabularRows, tableRowStarts: large.rowStarts)
      .frame(width: large.width).fixedSize().background(.white).environment(\.colorScheme, .light))
    doc.setFrameSize(doc.fittingSize)
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: large.width, height: SelectionView.rowHeight * 4))
    scroll.documentView = doc
    window.setContentSize(scroll.frame.size)
    window.contentView = scroll
    try await Task.sleep(for: .milliseconds(60))
    scroll.layoutSubtreeIfNeeded()
    doc.layoutSubtreeIfNeeded()
    guard let view = views(doc).first, let manager = view.layoutManager, let box = view.textContainer
    else { preconditionFailure("missing table") }
    view.scrollToVisible(NSRect(x: 0, y: view.bounds.height - scroll.frame.height,
      width: large.width, height: scroll.frame.height))
    try await Task.sleep(for: .milliseconds(60))
    scroll.layoutSubtreeIfNeeded()
    let visible = view.visibleRect
    let preview = scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds)!
    scroll.cacheDisplay(in: scroll.bounds, to: preview)
    try preview.representation(using: .png, properties: [:])!
      .write(to: output.appendingPathComponent("last.png"))
    if !NSWorkspace.shared.isVoiceOverEnabled {
      guard let page = view.lastTableDraw else { preconditionFailure("table jump missed fragment path") }
      precondition(page.upperBound == rowCount && page.count <= 24, "unbounded table layout")
      let rows = view.indexedRows!
      precondition(rows.at(y: SelectionView.tableOffset(rowCount - 1)) == rowCount - 1)
      precondition(rows.at(character: large.text.length - 1) == rowCount - 1)
    }
    // Check the rendered rows before asking TextKit for geometry. Querying
    // a glyph range can itself force pending layout and hide a blank draw.
    for i in 0..<4 {
      let y0 = preview.pixelsHigh * i / 4, y1 = preview.pixelsHigh * (i + 1) / 4
      let ink = (y0..<y1).contains { y in
        (0..<(preview.pixelsWide / 3)).contains { x in
          guard let color = preview.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
          return color.alphaComponent > 0.8 && color.brightnessComponent < 0.5
        }
      }
      precondition(ink, "missing visible text in last four rows")
    }
    let end = (view.string as NSString).range(of: "第 \(rowCount - 1) 行")
    let last = manager.boundingRect(forGlyphRange: manager.glyphRange(forCharacterRange: end,
      actualCharacterRange: nil), in: box)
      .offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
    print("last row", last, "visible", visible)
    precondition(visible.contains(last) && abs(view.bounds.maxY - last.maxY - SelectionView.rowPadding) <= 1)
    print("PASS table copy, links, wrapping, sparse input and jumping to row \(rowCount)")
  }
}

extension MarkdownTest {
  @MainActor static func checkScrollPriority() async {
    let priority = ScrollPriority()
    let view = SelectableRun.makeTextView()
    let code = CodeDocument.Coordinator()
    let now = CACurrentMediaTime()
    priority.record(step: 2, at: now, previous: now - 0.01)
    precondition(!priority.deferring)
    priority.record(step: 22, at: now, previous: now - 0.01)
    precondition(priority.deferring && !ScrollPriority().deferring)
    // The source must be selectable immediately even when its colors wait.
    code.update("let stale = 1", closed: true, view: view, priority: priority)
    precondition(view.string == "let stale = 1" && code.highlight != nil)
    let stale = code.highlight!
    code.update("func f() {}", closed: true, view: view, priority: priority)
    let current = code.highlight!
    precondition(stale.isCancelled && view.string == "func f() {}")
    let selected = NSRange(location: 5, length: 1)
    view.setSelectedRange(selected)
    await current.value
    precondition(!priority.deferring && view.selectedRange() == selected)
    precondition(view.layoutManager?.temporaryAttribute(.foregroundColor,
      atCharacterIndex: 0, effectiveRange: nil) != nil)
    print("PASS scroll priority defers short-code highlighting, cancels stale work and resumes in place")
  }
}
