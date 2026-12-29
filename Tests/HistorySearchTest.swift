import Foundation

@main struct HistorySearchTest {
  static func checkListFallback() {
    for message in [
      "Invalid request: unknown variant `thread/search`, expected one of `initialize`, `thread/list`",
      "thread/search requires experimentalApi capability", "thread/search is not supported yet",
      "Method not found", "Unknown method: thread/search", "Unsupported method: thread/search",
    ] {
      precondition(HistorySearch.allowsListFallback(message))
    }
    for message in [
      "invalid cursor: unknown", "invalid cursor: method not found", "thread/search: account not found",
      "unsupported sortKey", "thread/search requires a non-empty searchTerm", "unknown field `currentAccountOnly`",
      "Invalid request: unknown variant `bad`, expected one of `thread/search`, `thread/list`",
      "thread/search/stream requires experimentalApi capability", "Method not found: thread/list",
      "experimental database unavailable", "",
    ] {
      precondition(!HistorySearch.allowsListFallback(message))
    }
    print("PASS only unavailable search methods permit a scoped history scan")
  }

  static func checkConversationHistory() {
    let a = UUID(), b = UUID(), c = UUID(), d = UUID()
    var history = ConversationHistory()
    precondition(!history.canGoBack && !history.canGoForward)
    for id in [a, b, c, c] { history.visit(id) }
    // A rejected selection does not consume its entry.
    let proposal = history.moving(forward: false)!
    precondition(proposal.current == b && history.current == c && !history.canGoForward)
    history = history.moving(forward: false)!
    precondition(history.current == b && history.canGoForward)
    history = history.moving(forward: false)!
    precondition(history.current == a && !history.canGoBack)
    history = history.moving(forward: true)!
    history.visit(b)
    precondition(history.current == b && history.moving(forward: true)?.current == c)
    history.visit(d)
    precondition(!history.canGoForward && history.moving(forward: false)?.current == b)
    history.visit(b)
    history.retain([a, b])
    precondition(history.moving(forward: false)?.current == a)
    history = history.moving(forward: false)!
    history.retain([a])
    precondition(!history.canGoBack && !history.canGoForward)
    history.visit(b)
    history.visit(nil)
    history.retain([a])
    history.visit(a)
    precondition(history.current == a && !history.canGoBack)
    history.visit(b)
    history.visit(c)
    history = history.moving(forward: false)!
    history.retain([a, c])
    precondition(history.current == nil && history.moving(forward: false)?.current == a &&
      history.moving(forward: true)?.current == c)
    history = ConversationHistory()
    for id in [a, b, a] { history.visit(id) }
    history = history.moving(forward: false)!
    history.retain([a])
    for direction in [true, false] {
      let selected = history.moving(forward: direction)!
      precondition(selected.current == a && !selected.canGoForward && !selected.canGoBack)
    }
    let ids = (0..<2048).map { _ in UUID() }
    for id in ids { history.visit(id) }
    for id in ids.suffix(51).dropLast().reversed() {
      history = history.moving(forward: false)!
      precondition(history.current == id)
    }
    precondition(!history.canGoBack)
    for id in ids.suffix(50) {
      history = history.moving(forward: true)!
      precondition(history.current == id)
    }
    precondition(!history.canGoForward)
    print("PASS immediate selections, rejected navigation, branching, tab closure and bounded history")
  }
  static func checkTabOrder() {
    let a = UUID(), b = UUID(), c = UUID(), d = UUID()
    var history = ConversationHistory()
    for id in [b, a, c] { history.visit(id) }
    let tabs = [a, b, c]
    precondition(history.adjacent(to: c, in: tabs, forward: true) == a)
    precondition(history.adjacent(to: c, in: tabs, forward: false) == b)
    precondition(history.moving(forward: false)?.current == a)
    precondition(history.adjacent(to: nil, in: tabs, forward: true) == a)
    precondition(history.adjacent(to: nil, in: tabs, forward: false) == c)
    precondition(history.adjacent(to: b, in: [b], forward: true) == nil)
    precondition(history.adjacent(to: a, in: [], forward: false) == nil)
    let many = tabs + (0..<12).map { _ in UUID() }
    for n in 1...8 { precondition(history.numbered(n, in: many) == many[n - 1]) }
    precondition(history.numbered(9, in: many) == many.last)
    precondition(history.numbered(9, in: tabs) == c && history.numbered(4, in: tabs) == nil)
    precondition(history.numbered(1, in: []) == nil && history.numbered(9, in: []) == nil)
    precondition(history.numbered(0, in: tabs) == nil && history.numbered(10, in: many) == nil)
    history.resetAccount(excluding: Set(tabs))
    history.visit(b, restoring: true)
    precondition(history.current == nil && !history.canGoBack)
    precondition(history.numbered(1, in: tabs) == nil && history.numbered(9, in: tabs) == nil)
    precondition(history.numbered(1, in: tabs + [d]) == d && history.numbered(9, in: [d] + tabs) == d)
    precondition(history.adjacent(to: b, in: [d, b, a, c], forward: false) == d)
    for forward in [true, false] {
      precondition(history.adjacent(to: c, in: tabs, forward: forward) == nil)
      precondition(history.adjacent(to: c, in: tabs + [d], forward: forward) == d)
    }
    history.visit(d)
    history.visit(b)
    precondition(history.adjacent(to: d, in: tabs + [d], forward: true) == b)
    precondition(history.numbered(1, in: tabs + [d]) == b && history.numbered(2, in: tabs + [d]) == d)
    history.retain([a, c, d])
    precondition(history.adjacent(to: d, in: [a, c, d], forward: false) == nil)
    print("PASS open tab order, wraparound, welcome view, closure, login change and explicit reselection")
    print("PASS numbered shortcuts, last tab past nine, empty positions and retained account tabs")
  }
  static func checkExcerpts() {
    let before = String(repeating: "旧消息", count: 80)
    let after = String(repeating: "新", count: 150)
    func check(_ query: String, in body: String, showing expected: String) {
      for cli in [false, true] {
        let snippet = HistorySearch.excerpt(before + body + after, matching: query, fromFullTextSearch: cli)
        precondition(snippet.contains(expected) && snippet.count <= 114)
        precondition(snippet.hasPrefix("…") && snippet.hasSuffix("…"))
      }
    }
    // A pasted term that fits takes priority over the 14 characters of context.
    for size in [98, 99, 111, 112] {
      let term = "首" + String(repeating: "🧑🏽‍💻", count: size - 2) + "尾"
      check(term, in: term, showing: term)
    }
    let padding = String(repeating: "x", count: 111)
    check("💻" + padding, in: "🧑🏽‍💻" + padding, showing: "🧑🏽‍💻" + padding)
    check(padding + "🧑🏽", in: padding + "🧑🏽‍💻", showing: padding + "🧑🏽‍💻")
    let term = "alpha\t  \nbeta"
    check(term, in: "Alpha Beta", showing: "Alpha Beta")
    check(term, in: "alpha beta" + before + "ALPHA\t  \nBETA", showing: "ALPHA BETA")
    let indented = "开始\n" + String(repeating: " ", count: 200) + "结束"
    check(indented, in: indented, showing: "开始 结束")
    print("PASS complete long keywords, collapsed CLI snippets and literal whitespace priority")
  }
  static func checkMatchedExcerpts() {
    let before = String(repeating: "上一段 aBc 🧑🏽‍💻\n", count: 8_000)
    let after = String(repeating: "后", count: 140)
    let query = "命中位置 CAFÉ 🧑🏽‍💻"
    let displayed = "命中位置 Cafe\u{301} 🧑🏽‍💻"
    let source = before + displayed + "\t继续\n" + after + query
    let snippet = HistorySearch.matchingExcerpt(source, query: query)!
    let hit = HistorySearch.Hit(thread: ["id": "local"], query: query,
      archived: false, loaded: .init(tab: UUID(), revision: 1), matchedSnippet: snippet)!
    precondition(hit.bodyMatch && hit.snippet.range(of: displayed + " 继续", options: .literal) != nil)
    precondition(hit.snippet == HistorySearch.excerpt(source, matching: query))
    precondition(HistorySearch.matchingExcerpt(source, query: "没有命中") == nil)

    let long = "首" + String(repeating: "🧑🏽‍💻中", count: 80) + "尾"
    let archivedBody = before + long + after
    let archived = HistorySearch.Hit(thread: ["id": "archived"], query: long,
      archived: true, matchedSnippet: HistorySearch.matchingExcerpt(archivedBody, query: long))!
    precondition(archived.archived && archived.bodyMatch && archived.snippet == "…" + long.prefix(112) + "…")
    print("PASS reused source match offsets, deep mixed Unicode hits and single clipping for legacy archive search")
  }
  static func checkLoadedHits() throws {
    let query = "是否要复测"
    let source = HistorySearch.Loaded(tab: UUID(), revision: 7)
    let updated = HistorySearch.Loaded(tab: source.tab, revision: 8)
    let other = HistorySearch.Loaded(tab: UUID(), revision: 7)
    precondition(source != updated && source != other)
    let server = ["a", "b"].map { ["thread": ["id": $0], "snippet": query + " · 服务器"] as [String: Any] }
    let page = try HistorySearch.Page(["data": server, "nextCursor": "next"],
      query: query, archived: false, cursor: "")
    func hit(_ id: String, _ loaded: HistorySearch.Loaded?, body: String = "是否要复测？", archived: Bool = false)
      -> HistorySearch.Hit {
      HistorySearch.Hit(thread: ["id": id], body: body, query: query, archived: archived, loaded: loaded)!
    }
    // An async question can be visible in the transcript but missing from thread/search.
    let body = String(repeating: "旧", count: 200) + "是否要复测？\n- 是\n- 否" + String(repeating: "新", count: 200)
    let extra = [
      hit("a", source), hit("excluded", source), hit("archived", source, archived: true),
      hit("title", source, body: ""), hit("noTab", nil), hit("q", nil),
      hit("q", source, body: body), hit("c", other), hit("q", updated),
    ]
    let merged = page.addingLoaded(extra, excluding: ["excluded", "b"])
    precondition(page.hits.map(\.id) == ["a", "b"] && merged.next == "next")
    precondition(merged.hits.map(\.id) == ["a", "b", "q", "c"])
    precondition(merged.hits.prefix(2).allSatisfy { $0.loaded == nil && $0.snippet.contains("服务器") })
    let local = merged.hits[2]
    precondition(local.loaded == source && local.bodyMatch && merged.hits[3].loaded == other)
    precondition(local.snippet.count <= 114 && local.snippet.contains("是否要复测？ - 是 - 否"))
    let many = (0..<64).map { hit("local-\($0)", .init(tab: UUID(), revision: 1)) }
    let loaded = HistorySearch.Page().addingLoaded(many + many, excluding: [])
    precondition(loaded.next.isEmpty && loaded.hits.map(\.id) == many.map(\.id))
    print("PASS local transcript hits, stable server ordering and cursor, tab revisions and bounded snippets")
  }
  static func checkArchivePagination() throws {
    var listing = ArchivePagination()
    func accept(_ ids: [String], _ next: String, _ expected: [Int]) throws {
      let indices = try listing.accept(ids: ids, next: next)
      precondition(indices == expected && listing.cursor == next)
    }
    precondition(listing.cursor.isEmpty)
    try accept(["one", "one", "two"], "A", [0, 2])
    try accept([], "B", [])
    for next in ["B", "A"] {
      precondition((try? listing.accept(ids: ["three"], next: next)) == nil && listing.cursor == "B")
    }
    precondition((try? listing.accept(ids: ["three", ""], next: "C")) == nil && listing.cursor == "B")
    try accept(["two", "three", "three"], "C", [1])
    listing.restored("one")
    listing.restored("four")
    try accept(["one", "four", "two"], "D", [])
    try accept(["four", "five"], "", [1])
    listing = ArchivePagination()
    try accept(["one", "four"], "A", [0, 1])
    try accept([], "", [])
    print("PASS archive deduplication, empty pages, cursor cycles, retries and restores until refresh")
  }
  static func checkArchiveTitles() throws {
    typealias Page = HistorySearch.Page
    let old = "旧名 Cafe\u{301}"
    let preview = String(repeating: "前", count: 220) + "🧑🏽‍💻 Café\n关键" + String(repeating: "后", count: 220)
    let rows: [[String: Any]] = [
      ["id": "a", "name": "改名 Café", "title": old, "preview": preview, "cwd": "/tmp", "updatedAt": 100],
      ["id": "a", "name": "重复 Café"],
      ["id": "b", "name": "新名称", "title": old, "preview": preview],
      ["id": "c", "name": "研究笔记", "preview": preview],
      ["id": "d", "cwd": "/tmp/Café", "name": "目录命中"],
      ["id": "e", "name": "第一行\nCafé"],
      ["id": "f", "name": NSNull(), "preview": "独立 Café"],
      ["id": "g", "preview": "不相关"],
    ]
    let page = try Page(archiveTitles: ["data": rows, "nextCursor": "next"], query: " \tCAFÉ\n", cursor: "now")
    let hits = page.hits
    precondition(page.next == "next" && hits.map(\.id) == ["a", "b", "c", "e", "f"])
    precondition(hits.allSatisfy { $0.archived && $0.archiveTitle && !$0.bodyMatch && $0.loaded == nil })
    precondition(hits[0].title == "改名 Café" && hits[0].snippet.isEmpty && hits[0].cwd == "/tmp")
    precondition(hits[0].updated == Date(timeIntervalSince1970: 100))
    precondition(hits[1].title == "新名称" && hits[1].snippet.utf8.elementsEqual(old.utf8))
    precondition(hits[2].snippet.contains("🧑🏽‍💻 Café 关键") && hits[2].snippet.count <= 114)
    precondition(hits[3].title == "第一行" && hits[3].snippet == "第一行 Café")
    precondition(hits[4].snippet == "独立 Café")
    let full = (0..<50).map { ["id": "\($0)", "name": "测试"] }
    let last = try Page(archiveTitles: ["data": full, "nextCursor": NSNull()], query: "测试", cursor: "now")
    precondition(last.hits.count == 50 && last.next.isEmpty)
    for term in [" \t\n", "无关"] {
      let empty = try Page(archiveTitles: ["data": rows, "nextCursor": "next"], query: term, cursor: "")
      precondition(empty.hits.isEmpty && empty.next == "next")
    }
    for bad: [String: Any] in [
      [:], ["data": full + [full[0]]], ["data": [["thread": rows[0]]]], ["data": [["id": ""]]],
      ["data": rows, "nextCursor": "now"], ["data": rows, "nextCursor": 42],
    ] {
      precondition((try? Page(archiveTitles: bad, query: "测试", cursor: "now")) == nil)
    }
    print("PASS archived names and preview context, title-only navigation, deduplication and strict paging")
  }
  static func checkSearchSpelling() throws {
    // thread/search distinguishes these spellings even though Swift's
    // default equality and the local title filter consider them equal.
    func query(_ text: String) -> HistorySearch.Query {
      .init(text, includeArchived: true, generation: 1)
    }
    precondition(query("标题") != .init("标题", includeArchived: false, generation: 1))
    precondition(query("标题") != .init("标题", includeArchived: true, generation: 2))
    for (term, other) in [("café", "cafe\u{301}"), ("cafe\u{301}", "café"),
      ("가", "가"), ("a\u{340}", "a\u{300}")] {
      precondition(term == other && query(term) != query(other))
      precondition(query(term) == query("  " + term + "\n"))
      precondition(HistorySearch.Term(term).matches(other, ""))
      for gap in ["，", String(repeating: "原", count: 32)] {
        // The excerpt includes text preceding the actual hit. A nearby
        // equivalent spelling must not become the target when reopened.
        let snippet = "... 旧记录 " + other + gap + "正确标题 " + term + String(repeating: "新", count: 100) + " ..."
        let row: [String: Any] = ["thread": ["id": "test"], "snippet": snippet]
        let page = try HistorySearch.Page(["data": [row]], query: term, archived: false, cursor: "")
        let shown = page.hits[0].snippet
        let match = shown.range(of: term, options: .caseInsensitive, locale: .current)!
        precondition(shown[match].utf8.elementsEqual(term.utf8) && shown.contains("正确标题"))
      }
    }
    print("PASS spelling changes restart full-text search and retain the CLI occurrence in context")
  }
  static func main() throws {
    checkListFallback()
    checkConversationHistory()
    checkTabOrder()
    checkExcerpts()
    checkMatchedExcerpts()
    try checkSearchSpelling()
    try checkLoadedHits()
    try checkArchivePagination()
    try checkArchiveTitles()
    for raw in ["  café", "café\r\n", "\tcafé  ", "　café　"] {
      let term = HistorySearch.Term(raw)
      precondition(term.text == HistorySearch.Query(raw, includeArchived: false, generation: 1).text)
      precondition(term.matches("旧 Café", "") && term.matches("", "/tmp/cafe\u{301}/project"))
      precondition(!term.matches("新标题", "/tmp/other"))
    }
    let spaced = HistorySearch.Term("\talpha  beta\r\n")
    precondition(spaced.matches("Alpha  Beta", "") && !spaced.matches("Alpha Beta", ""))
    precondition(HistorySearch.Term(" \t\n").matches("任意会话", ""))
    print("PASS pasted title, path and body query boundaries, preserving internal spaces")
    let query = HistorySearch.Query("  子串🧑🏽‍💻abc\n", includeArchived: true, generation: 3)
    let params = query.parameters(archived: true, cursor: "page-2")
    precondition(params["currentAccountOnly"] as? Bool == true && params["archived"] as? Bool == true)
    precondition(params["cursor"] as? String == "page-2" && params["searchTerm"] as? String == "子串🧑🏽‍💻abc")
    let legacy = query.parameters(archived: false, cursor: "", legacy: true)
    precondition(legacy["currentAccountOnly"] as? Bool == true && legacy["searchTerm"] == nil && legacy["cursor"] == nil)
    let body = String(repeating: "旧消息\n", count: 5000) + "子串🧑🏽‍💻AbC\t继续" + String(repeating: "中", count: 350)
    let row: [String: Any] = ["thread": ["id": "t1", "name": "会话\n摘要", "cwd": "/Demo"], "snippet": body]
    let duplicate: [String: Any] = ["thread": ["id": "t1", "name": "重复会话"], "snippet": "后续命中"]
    let page = try HistorySearch.Page(["data": [row, duplicate], "nextCursor": "page-3"],
      query: query.text, archived: true, cursor: "page-2")
    let hit = page.hits[0]
    precondition(page.hits.count == 1 && page.next == "page-3" && hit.archived && hit.title == "会话")
    precondition(hit.bodyMatch && !hit.archiveTitle)
    precondition(hit.snippet.contains("子串🧑🏽‍💻AbC 继续") && hit.snippet.count <= 114)
    precondition(!hit.snippet.contains("\n") && hit.snippet.hasPrefix("…") && hit.snippet.hasSuffix("…"))
    for text in ["两处  空格", String(repeating: "长", count: 150)] {
      let thread = ["id": "body"]
      let result = try HistorySearch.Page(["data": [["thread": thread, "snippet": text]]],
        query: text, archived: false, cursor: "")
      precondition(result.hits[0].bodyMatch && !result.hits[0].snippet.contains(text))
      let titleOnly = HistorySearch.Hit(thread: thread, body: "", query: text, archived: false)
      precondition(titleOnly?.bodyMatch == false)
      let scanned = HistorySearch.Hit(thread: thread, body: text, query: text, archived: false)
      precondition(scanned?.bodyMatch == true)
    }
    for bad: [String: Any] in [["data": [row], "nextCursor": "t"], ["data": [["id": "missing"]]], [:]] {
      precondition((try? HistorySearch.Page(bad, query: "测试", archived: false, cursor: "t")) == nil)
    }
    for end: [String: Any] in [[:], ["nextCursor": NSNull()], ["nextCursor": ""]] {
      let result = try HistorySearch.Page(end.merging(["data": [row]]) { previous, _ in previous },
        query: "测试", archived: true, cursor: "t")
      precondition(result.next.isEmpty)
    }
    for invalid: Any in [42, ["x"], ["cursor": "x"]] {
      let result: [String: Any] = ["data": [row], "nextCursor": invalid]
      precondition((try? HistorySearch.Page(result, query: "测试", archived: false, cursor: "")) == nil)
    }
    print("PASS account scoping, archive cursors, duplicate rows, bounded Unicode search snippets and malformed replies")

    let local = UUID()
    let active = try HistorySearch.Page(["data": [row]], query: query.text, archived: false, cursor: "")
    let pages = [false: active, true: page]
    let results = HistorySearch.Navigation(
      local: [local], recent: ["pinned", "t1"], pages: pages, archiving: nil)
    let order: [HistorySearch.Row] = [
      .local(local), .recent("pinned"), .recent("t1"),
      .history("t1", archived: false), .history("t1", archived: true),
    ]
    precondition(results.target(nil) == order.first && results.target(nil, step: -1) == order.first)
    for (i, item) in order.enumerated() {
      precondition(results.target(item) == item)
      precondition(results.target(item, step: 1) == order[min(i + 1, order.count - 1)])
      precondition(results.target(item, step: -1) == order[max(0, i - 1)])
    }
    let reordered = HistorySearch.Navigation(
      local: [], recent: ["t1", "pinned"], pages: pages, archiving: nil)
    precondition(reordered.target(.recent("pinned")) == .recent("pinned"))
    precondition(reordered.target(.recent("pinned"), step: -1) == .recent("t1"))
    precondition(reordered.target(.local(local)) == .recent("t1"))
    let promoted = HistorySearch.Navigation(local: [], recent: ["pinned", "t1"], pages: pages,
      archiving: nil, opened: ["t1": local])
    precondition(promoted.target(.local(local)) == .local(local))
    precondition(promoted.target(.recent("t1")) == .local(local))
    precondition(promoted.target(.local(local), step: -1) == .recent("pinned"))
    precondition(promoted.target(.local(local), step: 1) == .history("t1", archived: false))
    let unavailable = HistorySearch.Navigation(local: [], recent: [], pages: pages, archiving: "t1")
    precondition(unavailable.target(nil) == nil && unavailable.target(order.last, step: 1) == nil)
    print("PASS keyboard search order, title and message targets, bounds, reordering and pending archives")
  }
}
