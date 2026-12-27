import Foundation

@main struct HistorySearchTest {
  static func main() throws {
    let query = HistorySearch.Query("  子串🧑🏽‍💻abc\n", includeArchived: true, generation: 3)
    let params = query.parameters(archived: true, cursor: "page-2")
    precondition(params["currentAccountOnly"] as? Bool == true && params["archived"] as? Bool == true)
    precondition(params["cursor"] as? String == "page-2" && params["searchTerm"] as? String == "子串🧑🏽‍💻abc")
    let legacy = query.parameters(archived: false, cursor: "", legacy: true)
    precondition(legacy["currentAccountOnly"] as? Bool == true && legacy["searchTerm"] == nil && legacy["cursor"] == nil)
    let body = String(repeating: "旧消息\n", count: 5000) + "子串🧑🏽‍💻AbC\t继续" + String(repeating: "中", count: 350)
    let row: [String: Any] = ["thread": ["id": "t1", "name": "会话\n摘要", "cwd": "/Demo"], "snippet": body]
    let page = try HistorySearch.Page(["data": [row, row], "nextCursor": "page-3"],
      query: query.text, archived: true, cursor: "page-2")
    let hit = page.hits[0]
    precondition(page.hits.count == 1 && page.next == "page-3" && hit.archived && hit.title == "会话")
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
    let unavailable = HistorySearch.Navigation(local: [], recent: [], pages: pages, archiving: "t1")
    precondition(unavailable.target(nil) == nil && unavailable.target(order.last, step: 1) == nil)
    print("PASS keyboard search order, title and message targets, bounds, reordering and pending archives")
  }
}
