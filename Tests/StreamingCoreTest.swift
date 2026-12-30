import Foundation

// No AppKit, account or server. Exercise the same slices used for live rows and history.
@main struct StreamingCoreTest {
  static func checkReplyBurst() {
    let start = ContinuousClock.now
    let text = String(repeating: "试👩🏽‍💻e\u{301}a\r\n", count: 96)
    for (rate, expected) in [(0, 1), (30, 2), (60, 3), (120, 4)] {
      var policy = ReplyBurst(), suffix = text
      var output = "", pieces = 1
      while let cut = policy.cut(suffix, rate: rate, now: start) {
        output += suffix[..<cut]
        precondition(text.indices.contains(output.endIndex))
        suffix = String(suffix[cut...])
        pieces += 1
        precondition(pieces <= expected && !suffix.isEmpty)
      }
      precondition(pieces == expected && SourceText.identical(output + suffix, text))
    }
    var policy = ReplyBurst()
    for raw in ["普通增量", text + "|", "```swift\n" + text, String(repeating: "a", count: 8193)] {
      precondition(policy.cut(raw, rate: 120, now: start) == nil)
    }
    precondition(policy.cut(text, rate: 120, now: start) != nil)
    precondition(policy.cut(text + "| tail |", rate: 120, now: start) == nil)
    precondition(policy.cut(text, rate: 120, now: start.advanced(by: .milliseconds(46))) == nil)
    print("PASS bounded display batches, Unicode boundaries, structural skips and stall recovery")
  }

  static func checkTimelineOffsets() {
    var index = TimelineOffsets(), spans = [CGFloat]()
    func verify(_ index: TimelineOffsets, _ spans: [CGFloat]) {
      var y: CGFloat = 62
      precondition(index.count == spans.count && index.index(at: -40) == 0)
      for (i, span) in spans.enumerated() {
        precondition(index[i] == y && index.index(at: y) == i)
        y += span
        precondition(index.index(at: y - 0.25) == i)
      }
      precondition(index.end == y && index.index(at: y + 100) == max(0, spans.count - 1))
    }
    func replaceTail(_ start: Int, _ n: Int) {
      spans.removeLast(spans.count - start)
      for i in 0..<n { spans.append(CGFloat(i % 251 + 14) + 0.5) }
      let first = index.discardSuffix(from: start)
      for span in spans.dropFirst(first) { index.append(span) }
    }
    verify(index, spans)
    replaceTail(0, 100_000)
    verify(index, spans)
    let snapshot = index, original = spans
    for page in 1...20 {
      let prefix = (0...page).map { CGFloat($0 + page) * 2 }
      index.replacePager(with: prefix)
      spans.replaceSubrange(0..<1, with: prefix)
      for i in [0, page, 96, 32_768, spans.count - 1] {
        spans[i] = CGFloat(page + i % 301) + 0.25
        index.set(i, span: spans[i])
      }
      replaceTail(spans.count - 2, 3)
    }
    verify(index, spans)
    verify(snapshot, original)
    replaceTail(4, 20)  // A correction before the original first page.
    verify(index, spans)
    replaceTail(0, 0)
    verify(index, spans)
    print("PASS 100k row boundaries, sparse reflow, paging, append, correction and resize snapshot")
  }

  static func checkElasticLayout() {
    func moves(_ y: CGFloat, to target: CGFloat, previous: CGFloat = 500, maximum: CGFloat = 500) -> Bool {
      StreamViewport.needsLayoutScroll(from: y, to: target, previousMaximum: previous, maximum: maximum)
    }
    // A measurement can land on any frame, including the reversal.
    for y: CGFloat in [-12, -62, -45, 0, 512, 548, 501, 500] {
      precondition(!moves(y, to: StreamViewport.readingTop(y, maximum: 500)))
      precondition(!moves(y, to: 0, previous: 0, maximum: 0))
    }
    precondition(!moves(-32, to: 0, maximum: 560))  // Appending below the top edge.
    precondition(moves(-32, to: 500) && moves(540, to: 120))  // Return and search.
    precondition(moves(-32, to: 90, maximum: 590))  // Older rows inserted above.
    precondition(moves(540, to: 520, maximum: 520))  // A following reply grew.
    precondition(moves(490, to: 450, maximum: 450))  // The document shrank.
    precondition(!moves(120.5, to: 120) && moves(121, to: 120))

    func step(_ from: CGFloat, _ to: CGFloat) -> CGFloat {
      StreamViewport.readingDistance(from: from, to: to, maximum: 500)
    }
    precondition(step(548, 498) == 2 && step(4, -62) == 4)
    precondition(step(-62, 0) == 0 && step(500, 548) == 0 && step(510, -12) == 500)
    print("PASS native bounce across layout, edge changes, explicit jumps and reversal distance")
  }

  static func checkHistoryPrefetch() {
    var paging = HistoryPrefetch()
    func distance(_ step: CGFloat, _ time: Double, height: CGFloat = 800) -> CGFloat {
      paging.distance(up: step, height: height, at: time)
    }
    precondition(distance(40, 1) == 260)
    let fast = distance(40, 1.02)
    precondition(fast > 400 && fast < 800)
    paging.recordLoad(0.40)
    let delayed = distance(40, 1.04)
    precondition(delayed > fast)
    paging.recordLoad(0.06)
    precondition(distance(40, 1.06) < delayed)
    // A reversal, a seek, a long pause or a cancelled presentation breaks
    // the velocity estimate. Ordinary reading keeps the old trigger.
    precondition(distance(-20, 1.08) == 260 && distance(40, 1.10) == 260)
    precondition(distance(600, 1.12) == 260 && distance(40, 1.14) == 260)
    precondition(distance(40, 1.16) > 260 && distance(40, 2) == 260)
    paging.stop()
    precondition(distance(40, 2.02) == 260)
    for i in 1...10 {
      paging.recordLoad(30)
      precondition(distance(4, 2.02 + Double(i) * 0.01) == 260)
    }
    precondition(distance(4, 2.1201) == 260)
    precondition(distance(300, 2.13) == 1_200)
    precondition(distance(300, 2.14, height: 2_000) == 1_800)
    print("PASS bounded history prefetch by upward speed and recent page latency")
  }

  static func checkHistoryContext() {
    for gap in ["  ", "\t", "\n", "\r\n", "\n  "] {
      let term = "alpha\(gap)beta"
      let excerpt = "目标 alpha beta 内容"
      let locator = TranscriptLocator(term, snippet: "…\(excerpt)…")
      precondition(TranscriptLocator.excerptTerm(term) == "alpha beta")
      precondition(locator.match(excerpt) == nil)
      precondition(locator.match("其他 \(term)")?.preferred == false)
      let text = "\(excerpt)\n其他 \(term)\n目标 \(term) 内容"
      let found = locator.match(text)
      precondition(found?.preferred == true && found?.range == (text as NSString).range(of: term, options: .backwards))
    }
    for (term, excerpt) in [(".git", ".git 目录"), ("config.", "目标 config."), ("Café", "项目 cafe\u{301}")] {
      let locator = TranscriptLocator(term, snippet: excerpt)
      precondition(locator.match(excerpt)?.preferred == true && locator.match("其他 \(term)")?.preferred == false)
    }
    for (term, snippet, text) in [
      ("…", "目标 …", "前面 …，目标 …"),
      ("…", "…目标 …", "前面 …，目标 …"),
      ("…", "…目标…", "前面 …，…目标 后缀"),
      ("…内容", "…目标 …内容…", "前面 …内容，目标 …内容 后缀"),
      ("👩🏽‍💻…", "…目标 👩🏽‍💻…", "前面 👩🏽‍💻…，目标 👩🏽‍💻…"),
      ("…Café", "…目标 …Cafe\u{301}…", "前面 …Café，目标 …Café 后缀"),
      (".git", ".git 目录 ...", "其他 .git，目标 .git 目录内容"),
      ("config.", "... 目标 config. ...", "前面 config.，目标 config.文件"),
      (".", "... 目标 .", "其他 .，目标 ."),
      ("...", "... 目标 ...", "其他 ...，目标 ..."),
      ("…内容", "…内容 目标", "…内容 其他，…内容 目标"),
      ("命中", "目标 命中 Café", "前面 命中，目标 命中 Cafe\u{301}"),
      ("命中", "…Cafe\u{301} 命中…", "前面 命中，Café\n  命中"),
      ("命中", "目标éé命中", "前面命中，目标ée\u{301}命中"),
    ] {
      let locator = TranscriptLocator(term, snippet: snippet)
      let found = locator.match(text)
      precondition(found?.preferred == true && found?.range == (text as NSString).range(of: term, options: .backwards))
      precondition(locator.match("其他消息 \(term)")?.preferred == false)
    }
    // Both marks can be literal. Prefer the intact context over an
    // earlier occurrence that only fits after removing the first mark.
    let text = "目标 …，原文 …目标 …"
    let literal = TranscriptLocator("…", snippet: "…目标 …").match(text)
    let start = (text as NSString).range(of: "…目标 …").location
    precondition(literal?.preferred == true && literal?.range == NSRange(location: start, length: 1))
    let repeated = TranscriptLocator("…", snippet: "… …")
    precondition(repeated.match("其他 …")?.preferred == false && repeated.match("…\n…")?.preferred == true)
    print("PASS literal history jumps across collapsed whitespace, punctuation and combining marks")
  }

  static func checkFind() throws {
    var messages = ["👩🏽‍💻 研究\nA+B A+B", "tool A+B", "第二处 a+b", "caf\u{65}\u{301}"]
    func matches(_ query: String) throws -> TranscriptMatches {
      try TranscriptMatches.scan(query, count: messages.count) { i in
        messages[i].hasPrefix("tool") ? nil : (messages[i], messages[i])
      }
    }
    var results = try matches("a+b")
    precondition(results.hits.map(\.row) == [0, 0, 2])
    let first = results.selected!
    precondition(first.byteOffset(in: messages[0], query: "a+b") == "👩🏽‍💻 研究\n".utf8.count)
    let excerpt = first.excerpt(in: messages[0], query: "a+b")
    precondition(excerpt?.match == "A+B" && excerpt?.before == "👩🏽‍💻 研究 " && excerpt?.after == " A+B")
    let long = String(repeating: "🎈", count: 16) + "👉🏾" + String(repeating: "中", count: 29)
    let finger = try TranscriptMatches.scan("👉🏾", count: 1) { _ in ("user", long) }
    let clipped = finger.selected?.excerpt(in: long, query: "👉🏾")
    precondition(clipped?.before == "…" + String(repeating: "🎈", count: 12))
    precondition(clipped?.match == "👉🏾" && clipped?.after == String(repeating: "中", count: 24) + "…")
    for (term, whole) in [("💻", "👩🏽‍💻"), ("🇨", "🇨🇳"), ("🇳", "🇨🇳")] {
      let source = "前缀" + whole + "后缀"
      let result = try TranscriptMatches.scan(term, count: 1) { _ in ("emoji", source) }
      let hit = result.selected!
      let excerpt = hit.excerpt(in: source, query: term)
      precondition(excerpt?.before == "前缀" && excerpt?.match == whole && excerpt?.after == "后缀")
      let literal = (source as NSString).range(of: term)
      let prefix = (source as NSString).substring(to: literal.location)
      precondition(hit.range == literal && hit.byteOffset(in: source, query: term) == prefix.utf8.count)
    }
    let mid = TranscriptMatches.Hit(id: "text", row: 0, range: NSRange(location: 1, length: 1))
    precondition(mid.byteOffset(in: "🙂", query: "b") == nil)
    precondition(first.byteOffset(in: "短", query: "a+b") == nil)
    precondition(first.byteOffset(in: messages[0].replacingOccurrences(of: "A+B", with: "A-B"), query: "a+b") == nil)
    results.move(-1)
    precondition(results.index == 2)
    results.move(2)
    precondition(results.selected?.byteOffset(in: messages[0], query: "a+b") == "👩🏽‍💻 研究\nA+B ".utf8.count)
    let second = results.selected
    messages.insert("earlier a+b", at: 0)
    results = try matches("a+b")
    results.restore(second)
    precondition(results.index == 2 && results.selected?.row == 1)
    results.move(1)
    results.select(.init(term: "A+B", id: messages[1], offset: second?.range.location))
    precondition(results.index == 2)
    results.select(.init(term: "A+B", id: messages[1], offset: nil))
    precondition(results.index == 1)
    let accent = try matches("É")
    precondition(accent.selected?.range == NSRange(location: 3, length: 2))
    let empty = try matches("")
    precondition(empty.selected == nil)
    var live = try matches("a+b")
    live.move(2)
    let selected = live.selected
    messages[messages.count - 1] += " A+"
    for delta in ["b", "A", "+B👨🏽‍💻", "\r\n", "A+B"] {
      messages[messages.count - 1] += delta
      let tail = messages.last!
      live = try live.rescanningLast("a+b", row: messages.count - 1, id: tail, text: tail)
      live.restore(selected)
      let full = try matches("a+b")
      precondition(live.index == 2 && live.clipped == full.clipped)
      precondition(live.hits.map(\.row) == full.hits.map(\.row))
      precondition(live.hits.map(\.range) == full.hits.map(\.range))
    }
    let dense = String(repeating: "中", count: TranscriptMatches.limit + 1)
    let bounded = try TranscriptMatches.scan("中", count: 1) { _ in ("a", dense) }
    precondition(bounded.clipped && bounded.hits.count == TranscriptMatches.limit)
    let fullPrefix = String(repeating: "e", count: TranscriptMatches.limit)
    let partial = try TranscriptMatches.scan("e", count: 2) { ($0.description, $0 == 0 ? fullPrefix : "e") }
    let combined = try partial.rescanningLast("e", row: 1, id: "1", text: "e\u{301}")
    precondition(partial.clipped && !combined.clipped && combined.hits.count == TranscriptMatches.limit)
    let source = "## 命中\r\n\r\n🙂 **命中**，再次命中"
    let last = (source as NSString).range(of: "命中", options: .backwards)
    let shown = TranscriptMatches.renderedHit(last, query: "命中", source: source, runs: ["命中", "🙂 命中，再次命中"])
    precondition(shown?.row == 1 && shown?.range == NSRange(location: 8, length: 2))
    let identical = ["一、命中", "一、命中"]
    let selection = (identical[0] as NSString).range(of: "命中")
    for separator in ["\n", "\r\n", "\r\n\r\n"] {
      for lines in [["一、**命中**", "一、命中"], ["一、命中", "**一、命中**"]] {
        let body = lines.joined(separator: separator)
        let found = try TranscriptMatches.scan("命中", count: 1) { _ in ("", body) }
        for row in identical.indices {
          let range = TranscriptMatches.sourceRange(selection, row: row, source: body, runs: identical)
          precondition(range == found.hits[row].range)
          let roundTrip = TranscriptMatches.renderedHit(range!, query: "命中", source: body, runs: identical)
          precondition(roundTrip?.row == row && roundTrip?.range == selection)
        }
      }
    }
    let hidden = "[标题](https://site/命中)\n命**中**"
    let destination = (hidden as NSString).range(of: "命中")
    let visible = ["标题", "命中"]
    precondition(TranscriptMatches.renderedHit(destination, query: "命中", source: hidden, runs: visible) == nil)
    precondition(TranscriptMatches.sourceRange(NSRange(location: 0, length: 2),
      row: 1, source: hidden, runs: visible) == nil)
    let inline = hidden.replacingOccurrences(of: "\n", with: "")
    precondition(TranscriptMatches.renderedHit(destination, query: "命中", source: inline, runs: ["标题命中"]) == nil)
    precondition(TranscriptMatches.sourceRange(selection, row: 0, source: inline, runs: ["标题命中"]) == nil)
    let file = "[源文件](Sources/Test.swift)"
    let label = (file as NSString).range(of: "源文件")
    precondition(TranscriptMatches.renderedHit(label, query: "源文件", source: file,
      runs: ["\u{FFFC}\u{2009}源文件"])?.range.location == 2)
    precondition(TranscriptMatches.sourceRange(selection, row: 0, source: "## 标题\n一、命中\n---\n一、**命中**",
      runs: identical) == nil)
    for value in ["𠮷x", "x🙂", "👩🏽‍💻x", "x👩🏽‍💻"] {
      let body = "- [x] \(value)\n- \(value)"
      let found = try TranscriptMatches.scan("x", count: 1) { _ in ("", body) }
      let rows = found.hits.map {
        TranscriptMatches.renderedHit($0.range, query: "x", source: body, runs: [value, value])?.row
      }
      precondition(rows == [nil, 0, 1])
    }
    let list = "- [x] 取值 x\n- 取值 x"
    let checks = try TranscriptMatches.scan("x", count: 1) { _ in ("list", list) }
    let rows = checks.hits.map {
      TranscriptMatches.renderedHit($0.range, query: "x", source: list, runs: ["取值 x", "取值 x"])?.row
    }
    precondition(rows == [nil, 0, 1])
    let link = "[repo](https://example.org/topic)\n查找 topic\n再搜 topic"
    let links = try TranscriptMatches.scan("topic", count: 1) { _ in ("link", link) }
    let mapped = links.hits.map {
      TranscriptMatches.renderedHit($0.range, query: "topic", source: link, runs: ["repo", "查找 topic", "再搜 topic"])?.row
    }
    precondition(mapped == [nil, 1, 2])
    let ambiguous = "- x\n- [x] 完成\n取值 `x`"
    let early = (ambiguous as NSString).range(of: "x")
    precondition(TranscriptMatches.renderedHit(early, query: "x", source: ambiguous,
      runs: ["x", "完成", "取值 x"])?.row != 2)
    precondition(TranscriptMatches.renderedHit(NSRange(location: 0, length: 1), query: "中",
      source: dense, runs: [dense]) == nil)
    print("PASS find in loaded messages, repeated Unicode hits, live edits, wrap, paging and bounded results")
  }

  static func main() throws {
    checkReplyBurst()
    checkHistoryContext()
    try checkFind()
    let head = String(repeating: "a", count: 481) + "\n\nb\n\nc\n\n"
    var slices = ReplySlices()
    _ = slices.render(head + "x")
    slices.appendVerified(head + "x\n\ny\n\nz\n\nw")
    precondition(slices.pieces == [head, "x\n\ny\n\nz\n\n", "w"])
    precondition(slices.render("修正\r") == ["修正\r"])
    precondition(slices.render("修正\r\n正文") == ["修正\r\n正文"])
    precondition(slices.render("") == [""])
    // Swift equality alone also accepts canonically equivalent source edits.
    for (a, b) in [("é", "e\u{301}"), ("a\u{340}", "a\u{300}"), ("가", "가")] {
      precondition(a == b && !SourceText.identical(a, b))
      precondition(!SourceText.starts(a + "后", with: b))
      precondition(!SourceText.starts(b + "后", with: a))
      for text in [a, b, b + "\0", b + "\0🙂", a, ""] {
        precondition(slices.render(text).joined().utf8.elementsEqual(text.utf8))
      }
    }
    precondition(SourceText.starts("e\u{301}", with: "e"))
    precondition(SourceText.starts("\r\n", with: "\r"))
    precondition(!SourceText.identical("x\0a", "x\0b"))

    for nl in ["\n", "\r", "\r\n", "\u{B}", "\u{C}", "\u{85}", "\u{2028}", "\u{2029}"] {
      let intro = "中文©…👩🏽‍💻e\u{301}" + nl + nl
      let table = ["|A|B|", "|---|---|", "|1|2|", "", ""].joined(separator: nl)
      let code = ["```swift", "let x = 1", "", "print(x)", "```", "", ""].joined(separator: nl)
      check([intro, table, code, "结束"])
    }
    check(["foo\n\n", "|\u{301}foo|"])
    let short = "a\nb\nc\nd\ne\n\n"
    for literal in ["~~", "``", "~~`", "``~"] { check([short + literal]) }
    for marker in ["~~~", "```", "|"] { check([short, marker]) }
    for symbol in ["\u{84}", "\u{86}", "\u{2027}", "\u{202A}", "\u{20A8}", "→", "©"] {
      check(["|\na\nb\nc\nd\n" + symbol + "\n\n", "尾" + symbol])
    }
    check(["```swift\n" + String(repeating: "长🙂", count: 100) + "\n```\r\n", "done"])
    check([String(repeating: "无换行🙂", count: 100)])
    // Exercise both UTF-8 scans across partial lines. Four leading spaces
    // keep the first marker inside code. Three close the original fence.
    let ticks = String(repeating: "`", count: 3)
    let indented = ticks + "swift\n    x\r\n    " + ticks + "\n\n\n\n\n   " + ticks + "\t\n"
    check([indented, "![图片](a.png)"])
    let prose = String(repeating: "本", count: 161) + "©…\n\n  $$\n\n\n\n\na+b$$\r\n\n"
    check([prose, "继续🙂"])
    let lead = String(repeating: "文", count: 161) + "\n1\n2\n3\n"
    for indent in [" \t", " \u{3000}"] {
      check([lead + indent + "$$\r\nx +\r\n\r\n2\r\n$$\r\n\r\n", "后续"])
      check([lead + indent + "\\[\nx +\n\n2\n\\]\n\n", "后续"])
    }
    let nearLimit = ["   $$", String(repeating: " ", count: 4080) + "x", "", "", "", "", "", "",
      "3", "$$", "", ""].joined(separator: "\r\n")
    check([lead + nearLimit, "继续"])
    for (open, close) in [("$$", "$$"), ("\\[", "\\]")] {
      let display = open + "\r\n" + String(repeating: "x +\r\n", count: 61)
        + "\r\n2\r\n" + close + "\u{3000}\r\n\r\n"
      check([lead + display, "继续"])
    }
    check(["\u{600}e\u{301}\n\n", ticks + "x\n\n\n\n\n" + ticks + "\n", "继续"])
    let intro = "说明\n\n", end = "结束"
    let embedded = "swift\nlet x = \"```\"\n\n\n\nprint(x)\n"
    let nested = "markdown\r\n```swift\r\n\r\n\r\nprint(1)\r\n```\r\n"
    for (ticks, source) in [("```", embedded), ("````", nested)] {
      let block = ticks + source + ticks + "\n"
      check([intro, block, end])
      precondition(ReplyFence.sections(intro + block + end) == [intro, source, "\n" + end])
      let open = intro + ticks + source
      precondition(ReplyFence.sections(open) == [intro, source])
    }
    // An outer Markdown example can itself contain an entire example.
    // Only a run of the same marker, at least as wide, may close it.
    for (outer, inner) in [("~~~~", "```"), ("````", "~~~")] {
      let body = "md\r\n\(inner)swift\r\nprint(1)\r\n\(inner)\r\n"
        + "\(outer.dropLast())\r\n\r\n\r\n\r\n  \(outer) literal\r\n"
      let block = "  \(outer)" + body + "   \(outer)\(outer)\t\r\n"
      check([intro + block, end])
      precondition(ReplyFence.sections(intro + block + end) == [intro, body, "\r\n" + end])
    }
    let tildeCode = "sh `example`\n\n\n\n\n\n$HOME\n"
    let tildes = "~~~" + tildeCode + "~~~\n"
    check([intro, tildes, end])
    precondition(!StreamViewport.isSinglePlainPiece("~~~txt\nx\n~~~"))
    precondition(ReplyFence.sections(tildes) == ["", tildeCode, "\n"])
    check(["~~~txt\n" + String(repeating: "一🙂\n\n", count: 70) + "~~~\n", end])
    for sample in ["内联 ```abc```", "    ```swift", "\u{0600}```", "\\```", "```bad`info",
      "~~删除~~", "看 ~~~ 示例", "    ~~~", "\\~~~", "~~`~``"] {
      precondition(ReplyFence.sections(sample) == [sample])
    }
    precondition(ReplyFence.sections("  ```swift\nx\n ````  \t\n") == ["", "swift\nx\n", "\n"])
    // Search windows may straddle a multi-byte scalar, a pair of ticks
    // or the first byte of the real delimiter. None can shift the boundary.
    for pad in 0..<12 {
      let prose = "中文🙂" + String(repeating: "x", count: pad) + " `x` ``y``\n"
      let body = "js\n" + String(repeating: "let x = `a + b`;\n", count: 500)
      let open = prose + "```" + body
      precondition(ReplyFence.sections(open) == [prose, body])
      precondition(ReplyFence.sections(open + "```\nOK") == [prose, body, "\nOK"])
    }
    for newline in ["\n", "\r", "\r\n", "\u{B}", "\u{C}", "\u{85}", "\u{2028}", "\u{2029}"] {
      let lead = "正文🙂" + newline
      let body = ["md", "  ```swift", "let s = \"行内 ~~~~~`示例\"", "  ```", ""].joined(separator: newline)
      let tail = newline + "后续"
      let source = lead + "   ~~~~" + body + "  ~~~~~\t" + tail
      precondition(ReplyFence.sections(source) == [lead, body, tail])
    }
    for symbol in ["\u{84}", "¥", "❨", "🌩", "\u{2027}", "\u{202A}", "👨‍💻"] {
      let prose = "行内 " + symbol + "```lang"
      precondition(ReplyFence.sections(prose) == [prose])
    }
    print("PASS literal backticks, mixed tilde and backtick fences, indentation, widths and nested examples")
    print("PASS short tail, correction, split Unicode, CRLF, tables and fences")

    var range = TextAppendRange()
    range.record(revision: 1, appending: "a")
    range.record(revision: 2, appending: "a")
    precondition(range.accepts("a", since: 0))
    range.record(revision: 3, appending: nil)
    range.record(revision: 4, appending: "a")
    precondition(!range.accepts("a", since: 2) && range.accepts("a", since: 3))
    range.record(revision: 5, appending: "b")
    precondition(!range.accepts("a", since: 4) && !range.accepts("b", since: 3))
    precondition(StreamViewport.shouldDefer(distanceBelow: 81, following: false, deferred: true))
    precondition(!StreamViewport.shouldDefer(distanceBelow: 80, following: false, deferred: true))
    precondition(!StreamViewport.shouldDefer(distanceBelow: 160, following: false, deferred: false))
    precondition(!StreamViewport.shouldDefer(distanceBelow: 999, following: true, deferred: true))
    print("PASS revision barriers and viewport thresholds")

    // Rubber-banding a one-screen preview must not cancel the pending
    // bookmark. A pull toward older turns is still a paging gesture.
    func actions(_ trace: [CGFloat], maximum: CGFloat, canResume: Bool) -> [StreamViewport.ScrollAction] {
      zip(trace, trace.dropFirst()).map {
        StreamViewport.scrollAction(from: $0, to: $1, maximum: maximum, canResumeFollowing: canResume)
      }
    }
    for canResume in [true, false] {
      precondition(actions([0, -18, -46, -10, 0, 20, 0], maximum: 0, canResume: canResume)
        == [.pullEarlier, .pullEarlier, .bounce, .bounce, .bounce, .bounce])
    }
    let overTop: [CGFloat] = [50, -12, -62, -45, 0, 9]
    precondition(actions(overTop, maximum: 500, canResume: true)
      == [.move, .pullEarlier, .bounce, .bounce, .move])
    precondition(overTop.map { StreamViewport.readingTop($0, maximum: 500) } == [50, 0, 0, 0, 0, 9])
    precondition(actions([500, 512, 530, 501, 500, 492], maximum: 500, canResume: false)
      == [.bounce, .bounce, .bounce, .bounce, .move])
    precondition(actions([500, 512], maximum: 500, canResume: true) == [.move])
    let reversal: [CGFloat] = [500, 499.5, 496, 497, 499, 499.75, 500, 514]
    precondition(reversal.map { StreamViewport.followsTail(afterScrollTo: $0, maximum: 500) }
      == [true, false, false, false, false, true, true, true])
    print("PASS elastic scrolling, short preview, top paging, small reversal and deliberate return")
    checkTimelineOffsets()
    checkElasticLayout()
    checkHistoryPrefetch()

    for old: CGFloat in [0, 88, 180] {
      for new: CGFloat in [0, 88, 180] {
        let edge = 720 - max(old, new)
        for y: CGFloat in [51, edge - 0.5, edge, edge + 0.5, 700, 719, 720, 50_011] {
          let mark = StreamViewport.neighborOffset(-y, height: 720, footer: old)
          let offset = StreamViewport.neighborOffset(mark, height: 720, footer: new)
          precondition(offset == (y < edge ? -y : 0))
        }
      }
    }
    precondition(StreamViewport.neighborOffset(69, height: 720, footer: 88) == 69)
    print("PASS neighbor fallback across composer occlusion, collapse and growth")

    var momentum = ReturnMomentum()
    precondition(!momentum.consume(.momentum, at: 0))
    momentum.jump(at: 1)
    precondition(!momentum.consume(.lifted, at: 1.01))
    for i in 1...60 {
      precondition(momentum.consume(.momentum, at: 1.01 + Double(i) / 60))
    }
    precondition(momentum.consume(.momentumEnded, at: 2.02) && !momentum.active)
    momentum.jump(at: 3)
    precondition(!momentum.consume(.direct, at: 3.01))
    precondition(!momentum.consume(.momentum, at: 3.02))
    momentum.jump(at: 4)
    precondition(!momentum.consume(.momentum, at: 5) && !momentum.active)
    print("PASS return across finger lift, continuous inertia, new input and missing end")

    #if TANDEM_RUST
      checkWire()
    #endif
  }

  static func check(_ expected: [String]) {
    let input = expected.joined()
    var live = ReplySlices(), prefix = ""
    for scalar in input.unicodeScalars {
      let frozen = live.pieces.dropLast()
      prefix.unicodeScalars.append(scalar)
      live.appendVerified(prefix)
      precondition(live.pieces.joined().utf8.elementsEqual(prefix.utf8))
      precondition(live.pieces.starts(with: frozen))
      var history = ReplySlices()
      precondition(live.pieces == history.render(prefix), "batch-dependent split at \(prefix.debugDescription)")
    }
    precondition(live.pieces == expected, "wrong slices: \(live.pieces)")
  }

  #if TANDEM_RUST
    static func checkWire() {
      var wire = CodexWire()
      let event = #"{"method":"item/agentMessage/delta","params":{"threadId":"demo","turnId":"t","itemId":"live","delta":"继续🙂\n"}}"# + "\n"
      let marker = #"{"method":"turn/completed"}"#
      let data = Data(("skip" + String(repeating: event, count: 65) + marker + "\n" + event).utf8).dropFirst(4)
      guard let result = wire.decode(data), result.count == 4,
        case .deltas(let first) = result[0], case .deltas(let second) = result[1],
        case .original(let range) = result[2], case .deltas(let last) = result[3]
      else { preconditionFailure("lost batch or fallback boundary") }
      precondition(first.count == 64 && second.count == 1 && last.count == 1)
      precondition(data[range].elementsEqual(marker.utf8))
      precondition((first + second + last).allSatisfy {
        $0.threadID == "demo" && $0.turnID == "t" && $0.itemID == "live" && $0.text == "继续🙂\n"
      })
      precondition(wire.decode(data.dropLast()) == nil)
      let mark = "\u{feff}"
      for encoded in [mark, "\\uFEFF", "\\ufEff"] {
        let params = #"{"threadId":"\#(encoded)a","turnId":"\#(encoded)b","itemId":"\#(encoded)c","delta":"\#(encoded)"}"#
        let record = #"{"method":"item/agentMessage/delta","params":\#(params)}"# + "\n"
        guard let batch = wire.decode(Data(record.utf8)), case .deltas(let chunk) = batch.first,
          chunk.count == 1 else { preconditionFailure("missing UTF-8 delta") }
        let first = chunk[0]
        precondition(first.threadID == mark + "a" && first.turnID == mark + "b" && first.itemID == mark + "c")
        precondition(first.text.utf8.elementsEqual(mark.utf8))
      }
      print("PASS field markers in Rust UTF-8 slices and escaped input")
      print("PASS Swift/Rust batch boundary, fallback, nonzero Data index and incomplete input")
    }
  #endif
}
