import Foundation

#if LIVE
  @testable import TandemCore
#endif

@MainActor enum SearchPreviewChecks {
  private final class Index: HistoryTabSource {
    var generation = 7
    var archivingID: String?
    var tabs = [Chat]()
    func searchIsCurrent(_ generation: Int) -> Bool { generation == self.generation }
    func searchableTabs(for request: HistorySearch.Query) -> [Chat] {
      searchIsCurrent(request.generation) ? tabs : []
    }
  }

  static func run() async throws {
    typealias Row = HistorySearch.Row
    let index = Index(), raw = " 关键词  "
    let query = HistorySearch.Query(raw, includeArchived: true, generation: index.generation)
    let session = Session(id: "local", title: "Café", cwd: "/Demo")
    let tab = Chat(.codex, session, session.cwd)
    defer { tab.close() }
    tab.lines = [Line(id: "lookup", kind: .agent, text: "仅已加载消息中的关键词")]
    tab.historyReady = true
    index.tabs = [tab]
    var connections = 0, regular = 0, archives = 0, confirmations = 0
    // Inject all RPC operations, including connect. No CLI, disks, real
    // accounts or windows are involved in exercising the production pager.
    let history = HistoryLookup(connect: { _ in connections += 1 }, confirmTabs: { _, params in
      precondition(params["includedThreadIds"] as? [String] == [session.id])
      confirmations += 1
      if confirmations == 1 { try await Task.sleep(for: .seconds(5)) }
      return ["data": [["id": session.id]]]
    }, searchTitles: { _, _ in
      ["data": [["id": "title", "name": "已改名", "preview": "首条提问的关键词"]]]
    }, searchThreads: { _, params in
      let archived = params["archived"] as? Bool == true
      if archived {
        archives += 1
        if archives == 1 { try await Task.sleep(for: .seconds(5)) }
      } else { regular += 1 }
      let second = params["cursor"] as? String == "next"
      let id = (archived ? "archived" : "current") + (second ? "-2" : "-1")
      return ["data": [["thread": ["id": id, "name": "结果", "cwd": "/Demo"],
        "snippet": "前文\n关键词\t后文 " + id]], "nextCursor": second ? "" : "next"]
    })
    defer { history.stop() }
    func wait(_ ready: () -> Bool) async throws {
      for _ in 0..<200 where !ready() { try await Task.sleep(for: .milliseconds(15)) }
      precondition(ready() && !history.failure)
    }
    func navigation() -> HistorySearch.Navigation {
      .init(local: [], recent: ["current-2"], pages: history.displayedPages, archiving: index.archivingID)
    }

    history.resume(query, in: index)
    try await wait { archives == 1 }
    history.pause(.init(input: raw, row: .history("current-1", archived: false), generation: 7))
    precondition(!history.busy && history.displayedPages[false]?.hits.first?.id == "current-1")
    history.resume(query, in: index)
    try await wait { confirmations == 1 }
    history.pause(.init(input: raw, row: .history("current-1", archived: false), generation: 7))
    history.resume(query, in: index)
    try await wait { !history.busy }
    precondition(regular == 1 && archives == 2 && confirmations == 2)
    let loaded = history.displayedPages[false]!.hits
    precondition(loaded.map(\.id) == ["current-1", "local"] && loaded.last?.loaded?.tab == tab.id)
    history.pause(.init(input: raw, row: .history("local", archived: false), generation: 7))
    history.resume(query, in: index)
    precondition(!history.busy && confirmations == 2 && connections == 3)
    for archived in [false, true] {
      history.page(archived: archived, forward: true)
      try await wait { !history.busy }
      precondition(history.number(archived) == 2)
    }

    let nav = navigation(), row = Row.history("archived-2", archived: true)
    let previous = nav.target(row, step: -1)!
    precondition(previous == .history("current-2", archived: false))
    precondition(nav.hit(for: .recent("current-2")) == nil)
    let hit = nav.hit(for: row)!
    let preview = HistorySearch.Preview(title: hit.title, cwd: hit.cwd, query: raw, hit: hit)
    precondition(preview.archived && hit.bodyMatch && preview.detail == "前文 关键词 后文 archived-2")
    let title = nav.hit(for: nav.target(row, step: 1)!)!
    precondition(title.archived && !title.bodyMatch && title.snippet == "首条提问的关键词")
    let path = HistorySearch.Preview(title: "代码", cwd: "/Demo/Projects/Tandem/Extra/Pages/关键词/文档", query: raw)
    precondition(path.detail.hasPrefix("…") && path.detail.contains("关键词/文档"))

    let count = connections, revision = history.revision(for: hit)
    history.page(archived: true, forward: false)
    history.pause(.init(input: raw, row: row, generation: 7))
    let last = history.position(generation: 7, in: index)!
    history.resume(query, in: index)
    precondition(!history.busy && connections == count && history.revision(for: hit) != revision)
    precondition(last.input == raw && navigation().target(last.row) == row)
    precondition(history.number(false) == 2 && history.number(true) == 2 && history.number(.titles) == 1)
    index.archivingID = hit.id
    precondition(navigation().hit(for: row) == nil)
    index.archivingID = nil
    history.archiveChanged(hit.id, archived: false)
    precondition(!history.contains(hit, for: query) && navigation().target(row) != row)
    history.page(archived: false, forward: false)
    try await wait { !history.busy }
    precondition(history.number(false) == 1 && history.number(true) == 2)
    precondition(confirmations == 3 && history.displayedPages[false]?.hits.last?.loaded?.tab == tab.id)

    history.pause(.init(input: raw, row: previous, generation: 7))
    index.generation += 1
    precondition(history.position(generation: 7, in: index) == nil && history.displayedPages.isEmpty)
    history.pause(.init(input: raw, row: previous, generation: 7))
    precondition(history.position(generation: 8, in: index) == nil)
    history.pause(.init(input: " \n", row: row, generation: 8))
    precondition(history.position(generation: 8, in: index) == nil)
    let model = Model(), recents = RecentStore(), sessions = Sessions()
    func result(_ input: String) -> RecentRow {
      RecentRow(item: RecentEntry(session), query: input, generation: nil, isSearchResult: true,
        chat: tab, selected: false, pinned: false, unread: false, store: recents, sessions: sessions, model: model)
    }
    precondition(result("Café") == result("Café") && result("Café") != result("Cafe\u{301}"))
    print("PASS search preview, cancel, retained sections and cursors, selection, archive and account isolation")
  }
}
