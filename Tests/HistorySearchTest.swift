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
    for bad: [String: Any] in [["data": [row], "nextCursor": "t"], ["data": [["id": "missing"]]], [:]] {
      precondition((try? HistorySearch.Page(bad, query: "测试", archived: false, cursor: "t")) == nil)
    }
    print("PASS account scoping, archive cursors, duplicate rows, bounded Unicode search snippets and malformed replies")
  }
}
