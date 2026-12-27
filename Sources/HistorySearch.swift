import Foundation

// Keep search results ephemeral. Never put message bodies, snippets, or
// queries into RecentCache. The CLI owns account isolation and pagination.
enum HistorySearch {
  // One conversation can appear both as a title match and a message match.
  // Only the latter should jump to the matching text. Keep the row identity
  // stable when a thread moves, gets pinned, or late search results arrive.
  enum Row: Hashable, Sendable {
    case local(UUID)
    case recent(String)
    case history(String, archived: Bool)
  }

  struct Navigation {
    private let rows: [Row]

    init(local: [UUID], recent: [String], pages: [Bool: Page], archiving: String?) {
      var order = local.map(Row.local) + recent.map(Row.recent)
      for archived in [false, true] {
        guard let page = pages[archived] else { continue }
        for hit in page.hits where hit.id != archiving {
          order.append(.history(hit.id, archived: archived))
        }
      }
      rows = order
    }

    func target(_ preferred: Row?, step: Int = 0) -> Row? {
      guard !rows.isEmpty else { return nil }
      let index = preferred.flatMap { rows.firstIndex(of: $0) } ?? 0
      return rows[min(rows.count - 1, max(0, index + step))]
    }
  }

  struct Query: Equatable, Sendable {
    let text: String
    let includeArchived: Bool
    let generation: Int

    init(_ input: String, includeArchived: Bool, generation: Int) {
      text = input.trimmingCharacters(in: .whitespacesAndNewlines)
      self.includeArchived = includeArchived
      self.generation = generation
    }
    func parameters(archived: Bool, cursor: String, legacy: Bool = false) -> [String: Any] {
      var params: [String: Any] = [
        "currentAccountOnly": true, "archived": archived, "limit": 50,
        "sortKey": "updated_at", "sortDirection": "desc",
      ]
      if !cursor.isEmpty { params["cursor"] = cursor }
      if !legacy { params["searchTerm"] = text }
      return params
    }
  }

  struct Hit: Identifiable, Sendable {
    let id: String
    let title: String
    let cwd: String
    let updated: Date?
    let archived: Bool
    let bodyMatch: Bool
    let snippet: String

    init?(thread: [String: Any], body: String, query: String, archived: Bool,
      fromFullTextSearch: Bool = false) {
      guard let key = thread["id"] as? String, !key.isEmpty else { return nil }
      id = key
      let name = ["name", "title", "preview"].compactMap { thread[$0] as? String }
        .first(where: { !$0.isEmpty }) ?? "未命名会话"
      title = String(name.prefix(120)).components(separatedBy: .newlines).first ?? name
      cwd = thread["cwd"] as? String ?? ""
      updated = (thread["updatedAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
      self.archived = archived
      // thread/search is body-only. The older list-and-scan fallback
      // passes an empty body for metadata hits. A displayed excerpt can
      // truncate a long query or collapse its whitespace.
      bodyMatch = fromFullTextSearch || !body.isEmpty
      snippet = HistorySearch.excerpt(body, matching: query)
    }
  }

  // Slice before normalizing whitespace, so a match deep in a long paragraph
  // survives truncation. Swift indices keep emoji and combining marks intact.
  static func excerpt(_ source: String, matching query: String) -> String {
    guard !query.isEmpty, !source.isEmpty else { return "" }
    let start = source.range(of: query, options: .caseInsensitive, locale: .current)?.lowerBound
      ?? source.startIndex
    let lo = source.index(start, offsetBy: -14, limitedBy: source.startIndex) ?? source.startIndex
    let hi = source.index(lo, offsetBy: 112, limitedBy: source.endIndex) ?? source.endIndex
    let body = source[lo..<hi].split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    return (lo == source.startIndex ? "" : "…") + body + (hi == source.endIndex ? "" : "…")
  }

  struct Page: Sendable {
    var hits = [Hit]()
    var next = ""
    enum Invalid: Error { case response, cursor }
    init() {}
    static func nextCursor(in result: [String: Any]) throws -> String {
      guard let value = result["nextCursor"], !(value is NSNull) else { return "" }
      guard let cursor = value as? String else { throw Invalid.cursor }
      return cursor
    }
    init(_ result: [String: Any], query: String, archived: Bool, cursor: String) throws {
      guard let rows = result["data"] as? [[String: Any]], rows.count <= 50 else { throw Invalid.response }
      var seen = Set<String>()
      for row in rows {
        guard let thread = row["thread"] as? [String: Any],
          let hit = Hit(thread: thread, body: row["snippet"] as? String ?? "", query: query,
            archived: archived, fromFullTextSearch: true)
        else { throw Invalid.response }
        if seen.insert(hit.id).inserted { hits.append(hit) }
      }
      next = try Self.nextCursor(in: result)
      guard next.isEmpty || next != cursor else { throw Invalid.cursor }
    }
  }
}
