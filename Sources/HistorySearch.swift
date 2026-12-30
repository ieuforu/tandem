import Foundation

// A history entry is a particular open tab. Two new chats can have the
// same directory, title and empty server ID. Never recreate a closed tab.
struct ConversationHistory: Equatable {
  private(set) var current: UUID?
  private var back = [UUID]()
  private var forward = [UUID]()
  private var previousAccount = Set<UUID>()
  var canGoBack: Bool { !back.isEmpty }
  var canGoForward: Bool { !forward.isEmpty }

  mutating func resetAccount(excluding open: Set<UUID>) {
    self = Self()
    previousAccount = open
  }

  // Step in opening order, independent of visit order, pinning and the
  // latest activity. A rejected/closing tab can still be the starting point.
  func adjacent(to selected: UUID?, in open: [UUID], forward: Bool) -> UUID? {
    guard !open.isEmpty else { return nil }
    var i = selected.flatMap { open.firstIndex(of: $0) } ?? (forward ? open.count - 1 : 0)
    for _ in open.indices {
      i = (i + (forward ? 1 : open.count - 1)) % open.count
      let id = open[i]
      if id != selected && !previousAccount.contains(id) { return id }
    }
    return nil
  }

  // The first eight shortcuts are absolute positions. Nine always
  // reaches the last open tab, including when more than nine are open.
  func numbered(_ number: Int, in open: [UUID]) -> UUID? {
    guard (1...9).contains(number) else { return nil }
    if number == 9 { return open.last { !previousAccount.contains($0) } }
    var remaining = number
    for id in open where !previousAccount.contains(id) {
      remaining -= 1
      if remaining == 0 { return id }
    }
    return nil
  }

  mutating func visit(_ id: UUID?, restoring: Bool = false) {
    guard id != current else { return }
    if let id {
      if restoring && previousAccount.contains(id) { return }
      // A deliberate selection can bring a retained local draft back.
      previousAccount.remove(id)
      if let current {
        back.append(current)
        if back.count > 50 { back.removeFirst() }
      } else if back.last == id {
        // Returning from the welcome view to the last remaining tab.
        back.removeLast()
      }
      forward.removeAll()
    }
    current = id
  }

  mutating func retain(_ open: Set<UUID>) {
    previousAccount.formIntersection(open)
    if let current, !open.contains(current) { self.current = nil }
    // Removing B from A → B → A must not leave an inert Back command.
    func compact(_ path: [UUID]) -> [UUID] {
      var kept = [UUID]()
      for id in path where open.contains(id) && kept.last != id { kept.append(id) }
      if let current, kept.last == current { kept.removeLast() }
      return kept
    }
    back = compact(back)
    forward = compact(forward)
  }

  // Propose a move on a copy. A login change can reject a selection.
  // The caller commits only after the requested tab becomes current.
  func moving(forward: Bool) -> Self? {
    var result = self
    guard let target = forward ? result.forward.popLast() : result.back.popLast() else { return nil }
    if let current {
      if forward { result.back.append(current) } else { result.forward.append(current) }
    } else {
      // Closing B while standing in the middle of A → B → A can leave
      // the same tab at both ends of the welcome view's history.
      if result.back.last == target { result.back.removeLast() }
      if result.forward.last == target { result.forward.removeLast() }
    }
    result.current = target
    return result
  }
}

// One archive listing. An empty page may still have a valid continuation.
struct ArchivePagination {
  private(set) var cursor = ""
  private var cursors = Set<String>()
  private var seen = Set<String>()

  mutating func accept(ids: [String], next: String) throws -> [Int] {
    // Reject the whole page before recording any IDs so a retry is safe.
    guard !ids.contains("") else { throw HistorySearch.Page.Invalid.response }
    guard next.isEmpty || cursors.insert(next).inserted else { throw HistorySearch.Page.Invalid.cursor }
    cursor = next
    return ids.indices.filter { seen.insert(ids[$0]).inserted }
  }

  // A restore from search may precede the item's first appearance here.
  mutating func restored(_ id: String) { seen.insert(id) }
}

// Keep search results ephemeral. Never put message bodies, snippets, or
// queries into RecentCache. The CLI owns account isolation and pagination.
enum HistorySearch {
  // A failed search must not trigger a scan of every conversation just
  // because a cursor, account or database error contains "unknown".
  static func allowsListFallback(_ message: String) -> Bool {
    let reason = message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if reason.hasPrefix("invalid request: unknown variant `thread/search`, expected ") { return true }
    if reason == "thread/search requires experimentalapi capability"
      || reason == "thread/search is not supported yet" { return true }
    return ["method not found", "unknown method", "unsupported method"].contains {
      reason == $0 || reason == $0 + ": thread/search"
    }
  }

  // One conversation can appear both as a title match and a message match.
  // Only the latter should jump to the matching text. Keep the row identity
  // stable when a thread moves, gets pinned, or late search results arrive.
  enum Row: Hashable, Sendable {
    case local(UUID)
    case recent(String)
    case history(String, archived: Bool)

    // A newly submitted chat can move from 工作中 into the server list
    // between an arrow key and Return. Its open tab is still the same.
    static func title(_ id: String, tab: UUID?) -> Self {
      tab.map(Self.local) ?? .recent(id)
    }
  }

  struct Navigation {
    private let rows: [Row]
    private let opened: [String: UUID]
    private let pages: [Bool: Page]

    init(local: [UUID], recent: [String], pages: [Bool: Page], archiving: String?,
      opened: [String: UUID] = [:]) {
      self.opened = opened
      self.pages = pages
      var order = local.map(Row.local) + recent.map { Row.title($0, tab: opened[$0]) }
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
      let index = preferred.flatMap { row in
        if case .recent(let id) = row { return rows.firstIndex(of: .title(id, tab: opened[id])) }
        return rows.firstIndex(of: row)
      } ?? 0
      return rows[min(rows.count - 1, max(0, index + step))]
    }

    // Resolve against the exact pages used to build the visible keyboard
    // order. Neither previewing a title nor hovering a message reads a tab.
    func hit(for row: Row) -> Hit? {
      guard case .history(let id, let archived) = row, rows.contains(row) else { return nil }
      return pages[archived]?.hits.first { $0.id == id }
    }
  }

  // Keep the field editor's raw value. Only trim the term used for
  // matching, sharing the same boundaries across titles, paths and RPC.
  struct Term {
    let text: String
    init(_ input: String) { text = input.trimmingCharacters(in: .whitespacesAndNewlines) }
    func matches(_ title: String, _ cwd: String) -> Bool {
      text.isEmpty || title.localizedCaseInsensitiveContains(text) || cwd.localizedCaseInsensitiveContains(text)
    }
  }

  struct Query: Equatable, Sendable {
    let text: String
    let includeArchived: Bool
    let generation: Int

    init(_ input: String, includeArchived: Bool, generation: Int) {
      text = Term(input).text
      self.includeArchived = includeArchived
      self.generation = generation
    }
    // thread/search can return different pages for canonically equivalent
    // spellings. Compare the exact term sent to the CLI after trimming.
    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.generation == rhs.generation && lhs.includeArchived == rhs.includeArchived
        && lhs.text.utf8.elementsEqual(rhs.text.utf8)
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

  // A local excerpt belongs to one open tab and one version of its transcript.
  struct Loaded: Sendable, Equatable {
    let tab: UUID
    let revision: Int
  }

  struct Hit: Identifiable, Sendable {
    let id: String
    let title: String
    let cwd: String
    let updated: Date?
    let archived: Bool
    let archiveTitle: Bool
    let bodyMatch: Bool
    let snippet: String
    let loaded: Loaded?

    init?(thread: [String: Any], body: String = "", query: String, archived: Bool,
      fromFullTextSearch: Bool = false, loaded: Loaded? = nil, archiveTitle: Bool = false,
      matchedSnippet: String? = nil) {
      guard let key = thread["id"] as? String, !key.isEmpty else { return nil }
      id = key
      let name = ["name", "title", "preview"].compactMap { thread[$0] as? String }
        .first(where: { !$0.isEmpty }) ?? "未命名会话"
      title = String(name.prefix(120)).components(separatedBy: .newlines).first ?? name
      cwd = thread["cwd"] as? String ?? ""
      updated = (thread["updatedAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
      self.archived = archived
      self.archiveTitle = archiveTitle
      self.loaded = loaded
      // A renamed thread may only match its older title or preview. Show
      // that context without asking the timeline to find a message.
      if archiveTitle {
        bodyMatch = false
        let visible = (thread["name"] as? String)?.isEmpty == false
          && title.localizedCaseInsensitiveContains(query)
        snippet = visible ? "" : HistorySearch.excerpt(body, matching: query)
        return
      }
      // A verified local match can pass its already-cropped excerpt.
      // thread/search is body-only, even when its snippet has no text.
      bodyMatch = matchedSnippet != nil || fromFullTextSearch || !body.isEmpty
      snippet = matchedSnippet ?? HistorySearch.excerpt(body, matching: query, fromFullTextSearch: fromFullTextSearch)
    }
  }

  struct Preview {
    let title: String
    let detail: String
    let archived: Bool
    let label: String
    let query: String

    init(title: String, cwd: String, query: String, hit: Hit? = nil) {
      let term = Term(query).text
      // A long path can match far beyond the part visible in its list row.
      func context(_ text: String, leading: Int) -> String {
        guard !term.isEmpty, let range = matchRange(in: text, query: term),
          text.index(text.startIndex, offsetBy: leading, limitedBy: range.lowerBound) != nil,
          let start = text.index(range.lowerBound, offsetBy: -8, limitedBy: text.startIndex)
        else { return text }
        return "…" + text[start...]
      }
      self.title = context(title, leading: 18)
      archived = hit?.archived == true
      label = archived ? "归档预览" : hit?.bodyMatch == true ? "正文预览" : "会话预览"
      if let hit, !hit.snippet.isEmpty {
        detail = hit.snippet
        self.query = term.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
      } else {
        detail = context(cwd, leading: 28)
        self.query = term
      }
    }
  }

  private static func matchRange(in source: String, query: String) -> Range<String.Index>? {
    source.range(of: query, options: .caseInsensitive, locale: .current)
  }

  static func matchingExcerpt(_ source: String, query: String) -> String? {
    guard let match = matchRange(in: source, query: query) else { return nil }
    return excerpt(source, matching: query, fromFullTextSearch: false, knownMatch: match)
  }

  static func excerpt(_ source: String, matching query: String, fromFullTextSearch: Bool = false) -> String {
    excerpt(source, matching: query, fromFullTextSearch: fromFullTextSearch, knownMatch: nil)
  }

  // Slice before normalizing whitespace, so a match deep in a long paragraph
  // survives truncation. A local scan can reuse indices into the same string.
  private static func excerpt(_ source: String, matching query: String, fromFullTextSearch: Bool,
    knownMatch: Range<String.Index>?) -> String {
    guard !query.isEmpty, !source.isEmpty else { return "" }
    func collapsed(_ text: Substring) -> String {
      text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
    func locate(_ term: String) -> Range<String.Index>? {
      if fromFullTextSearch,
        let hit = source.range(of: term, options: [.literal, .caseInsensitive], locale: .current) { return hit }
      return matchRange(in: source, query: term)
    }
    var term = query
    var match = knownMatch ?? locate(term)
    if match == nil {
      // The CLI can return an already flattened snippet. Prefer a literal
      // match when the same words also appear with different indentation.
      term = collapsed(query[...])
      if term != query { match = locate(term) }
    }
    let width = 112
    let start = match?.lowerBound ?? source.startIndex
    var lo = source.index(start, offsetBy: -14, limitedBy: source.startIndex) ?? source.startIndex
    var hi = source.index(lo, offsetBy: width, limitedBy: source.endIndex) ?? source.endIndex
    if let match, match.upperBound > hi {
      // Give up context before clipping the keyword. Long indentation
      // within a pasted code fragment takes just one space on screen.
      // Foundation can match just the laptop within 🧑🏽‍💻. Keep the
      // original character intact even when no context fits beside it.
      let whole = source.rangeOfComposedCharacterSequences(for: match)
      let term = collapsed(source[whole])
      let spare = width - term.count
      if spare < 0 { return (whole.lowerBound == source.startIndex ? "" : "…") + term.prefix(width) + "…" }
      let left = source[..<whole.lowerBound].suffix(min(14, spare))
      lo = left.startIndex
      hi = source.index(whole.upperBound, offsetBy: spare - left.count, limitedBy: source.endIndex)
        ?? source.endIndex
    }
    // The local jump uses the first equivalent match in this context.
    // Keep a second spelling out of the short prefix before the CLI hit.
    if fromFullTextSearch, let match, lo < match.lowerBound,
      let prior = source.range(of: term, options: [.caseInsensitive, .backwards],
        range: lo..<match.lowerBound, locale: .current) {
      lo = prior.upperBound
    }
    let body = collapsed(source[lo..<hi])
    return (lo == source.startIndex ? "" : "…") + body + (hi == source.endIndex ? "" : "…")
  }

  struct Page: Sendable {
    var hits = [Hit]()
    var next = ""
    enum Invalid: Error { case response, cursor }
    init() {}

    // Local matches supplement the server page without consuming its next cursor.
    func addingLoaded(_ extra: [Hit], excluding: Set<String>) -> Self {
      guard !extra.isEmpty else { return self }
      var result = self
      var seen = excluding
      seen.formUnion(hits.lazy.map(\.id))
      for hit in extra {
        guard !hit.archived, hit.loaded != nil, hit.bodyMatch, !hit.snippet.isEmpty,
          seen.insert(hit.id).inserted else { continue }
        result.hits.append(hit)
      }
      return result
    }

    static func nextCursor(in result: [String: Any]) throws -> String {
      guard let value = result["nextCursor"], !(value is NSNull) else { return "" }
      guard let cursor = value as? String else { throw Invalid.cursor }
      return cursor
    }

    // thread/list returns bare threads. Older servers may ignore its
    // searchTerm, so verify each match before exposing an archived row.
    init(archiveTitles result: [String: Any], query: String, cursor: String) throws {
      guard let rows = result["data"] as? [[String: Any]], rows.count <= 50 else { throw Invalid.response }
      next = try Self.nextCursor(in: result)
      guard next.isEmpty || next != cursor else { throw Invalid.cursor }
      let term = Term(query).text
      var seen = Set<String>()
      for thread in rows {
        guard let id = thread["id"] as? String, !id.isEmpty else { throw Invalid.response }
        guard !term.isEmpty, !seen.contains(id),
          let match = ["name", "title", "preview"].lazy.compactMap({ thread[$0] as? String })
            .first(where: { $0.localizedCaseInsensitiveContains(term) }),
          let hit = Hit(thread: thread, body: match, query: term, archived: true, archiveTitle: true)
        else { continue }
        seen.insert(id)
        hits.append(hit)
      }
    }

    init(_ result: [String: Any], query: String, archived: Bool, cursor: String) throws {
      guard let rows = result["data"] as? [[String: Any]], rows.count <= 50 else { throw Invalid.response }
      var seen = Set<String>()
      for row in rows {
        guard let thread = row["thread"] as? [String: Any], let id = thread["id"] as? String
        else { throw Invalid.response }
        // Keep the first hit and avoid scanning discarded snippets on the main actor.
        guard seen.insert(id).inserted else { continue }
        guard let hit = Hit(thread: thread, body: row["snippet"] as? String ?? "", query: query,
          archived: archived, fromFullTextSearch: true)
        else { throw Invalid.response }
        hits.append(hit)
      }
      next = try Self.nextCursor(in: result)
      guard next.isEmpty || next != cursor else { throw Invalid.cursor }
    }
  }
}
