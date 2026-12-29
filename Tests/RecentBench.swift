#if os(Linux)
import Foundation
#else
import Combine
import SwiftUI
#endif

@main struct Bench {
  #if os(Linux)
  @MainActor static func main() async {
    do { try await run() } catch { print("FAIL", error); exit(1) }
  }
  #else
  @MainActor static func main() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    Task { @MainActor in
      do { try await run(); exit(0) } catch { print("FAIL", error); exit(1) }
    }
    app.run()
  }
  #endif

  @MainActor static func run() async throws {
    guard let path = CommandLine.arguments.dropFirst().first else { throw Issue("Missing test directory") }
    let dir = URL(fileURLWithPath: path)
    let root = dir.appendingPathComponent("fixture")
    guard let home = ProcessInfo.processInfo.environment["CODEX_HOME"],
      URL(fileURLWithPath: home).resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path,
      try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty
    else { throw Issue("Search test requires an empty isolated CODEX_HOME") }
    if CommandLine.arguments.dropFirst(2).first == "--search" {
      try await testHistorySearch(in: root)
      return
    }
    #if os(Linux)
      throw Issue("Linux only supports --search")
    #else
      try await runNative(in: dir, root: root)
    #endif
  }

  // Populate only the temporary home created by recents.sh, before the CLI
  // has built its first local history index. Never use a developer's account.
  @MainActor static func testHistorySearch(in root: URL) async throws {
    // Real initialize.userAgent shapes. Reject old or ambiguous CLI
    // versions even when the trailing client version looks new enough.
    for token in ["tandem/0.168.0", "tandem/0.172.0-alpha.2", "tandem/0.172.0", "tandem/0.180.0"] {
      guard RPC.supportsScopedSearch(token + " (Mac OS; arm64) unknown (tandem; 0.16.0)") else {
        throw Issue("Did not recognize account-scoped CLI")
      }
    }
    for token in ["", "unknown", "tandem/0.130.0", "tandem/0.160.0", "tandem/0.167.9",
      "tandem/0.168.0-alpha.1", "tandem/0.180", "tandem/0.180.0garbage", "other/0.180.0"] {
      guard !RPC.supportsScopedSearch(token + " (tandem; 0.180.0)") else {
        throw Issue("Unsafe CLI admitted to history search")
      }
    }
    let timestamp = "2026-12-25T10:00:00.000Z"
    let needle = "独特测试正文"
    for i in 0...52 {
      let id = String(format: "019b5e88-5123-751b-8de8-12345678%04d", i)
      let folder = root.appendingPathComponent(i == 52 ? "archived_sessions" : "sessions/2026/12/25")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let file = folder.appendingPathComponent("rollout-2026-12-25T10-00-00-\(id).jsonl")
      var data = Data()
      func emit(_ type: String, _ payload: JSON) throws {
        let row: JSON = ["timestamp": timestamp, "type": type, "payload": payload]
        data.append(try JSONSerialization.data(withJSONObject: row))
        data.append(10)
      }
      let prompt = "问题 \(i)"
      let reply = "回答 \(i) · \(needle) 🧑🏽‍💻"
      try emit("session_meta", ["id": id, "timestamp": timestamp, "cwd": root.path,
        "originator": "codex_cli_rs", "cli_version": "0.130.0", "source": "cli", "model_provider": "openai"])
      try emit("event_msg", ["type": "task_started", "turn_id": id])
      try emit("response_item", ["type": "message", "role": "user",
        "content": [["type": "input_text", "text": prompt]]])
      try emit("event_msg", ["type": "user_message", "message": prompt,
        "images": [], "local_images": [], "text_elements": []])
      try emit("response_item", ["type": "message", "role": "assistant",
        "content": [["type": "output_text", "text": reply]]])
      try emit("event_msg", ["type": "agent_message", "message": reply])
      try emit("response_item", ["type": "message", "role": "developer",
        "content": [["type": "input_text", "text": "hiddenprobe developer"]]])
      try emit("response_item", ["type": "function_call_output", "call_id": "call-01", "output": "hiddenprobe tool"])
      try emit("event_msg", ["type": "task_complete", "turn_id": id, "last_agent_message": reply])
      try data.write(to: file)
    }
    var archiveReads = 0
    let search = HistoryLookup(searchThreads: { source, params in
      if params["archived"] as? Bool == true {
        archiveReads += 1
        if archiveReads == 1 { throw Issue("Archive offline") }
      }
      return try await source.call("thread/search", params)
    })
    defer { search.stop() }
    func waitForSearch(failure: Bool = false) async throws {
      for _ in 0..<600 where search.busy { try await Task.sleep(for: .milliseconds(50)) }
      guard !search.busy, search.failure == failure else { throw Issue("Unexpected search status or timeout") }
    }
    search.start(.init("discard", includeArchived: false, generation: 1))
    let query = HistorySearch.Query(needle, includeArchived: true, generation: 2)
    search.start(query)
    try await waitForSearch(failure: true)
    guard let first = search.pages[false], !first.next.isEmpty, first.hits.count == 50,
      search.pages[true] == nil, archiveReads == 1 else { throw Issue("Lost partial results") }
    search.page(archived: false, forward: true)
    guard search.busy, search.number(false) == 1, search.pages[false]?.hits.map(\.id) == first.hits.map(\.id)
    else { throw Issue("Page advanced before search results arrived") }
    try await waitForSearch(failure: true)
    guard let second = search.pages[false], second.next.isEmpty, second.hits.count == 2,
      Set((first.hits + second.hits).map(\.id)).count == 52, search.number(false) == 2
    else { throw Issue("Search did not reach threads beyond the first 50") }
    search.retry(query)
    try await waitForSearch()
    guard archiveReads == 2, let archived = search.pages[true], archived.hits.count == 1,
      archived.hits[0].archived, archived.hits[0].id.hasSuffix("0052"),
      (first.hits + archived.hits).allSatisfy({ $0.snippet.contains(needle) && !$0.title.contains(needle) }),
      search.number(false) == 2, search.pages[false]?.hits.map(\.id) == second.hits.map(\.id)
    else { throw Issue("Retry lost the current page or failed to recover archived results") }
    let expired = HistorySearch.Query(needle, includeArchived: true, generation: 1)
    precondition(!search.contains(archived.hits[0], for: expired))
    precondition(!search.contains(first.hits[0], for: query) && search.contains(archived.hits[0], for: query))
    print("PASS partial search failure, independent archive retry and active page retention")
    search.page(archived: false, forward: false)
    guard search.busy, search.number(false) == 2, search.pages[false]?.hits.map(\.id) == second.hits.map(\.id)
    else { throw Issue("Page retreated before search results arrived") }
    try await waitForSearch()
    guard search.number(false) == 1, search.pages[false]?.hits.map(\.id) == first.hits.map(\.id)
    else { throw Issue("Search back failed") }
    #if os(Linux)
      // Inject the same confirmed changes without the Combine sidebar.
      func confirm(_ hit: HistorySearch.Hit, archived: Bool) {
        search.archiveChanged(hit.id, archived: archived)
      }
    #else
      let index = RecentStore()
      let changes = index.archiveChanged.sink { change in
        search.archiveChanged(change.id, archived: change.archived)
      }
      defer { changes.cancel() }
      func confirm(_ hit: HistorySearch.Hit, archived: Bool) {
        index.didChange(archived ? .archive : .library, row: index.session(for: hit))
      }
    #endif
    let shown = first.hits[0], pending = second.hits[0], restored = archived.hits[0]
    search.page(archived: false, forward: true)
    precondition(search.busy && search.contains(shown, for: query))
    confirm(shown, archived: true)
    confirm(pending, archived: true)
    precondition(!search.contains(shown, for: query) && search.number(false) == 1)
    try await waitForSearch()
    precondition(!search.contains(pending, for: query) && search.number(false) == 2)
    precondition(search.contains(second.hits[1], for: query) && search.contains(restored, for: query))
    let revision = search.archivePageRevision
    confirm(restored, archived: false)
    precondition(!search.contains(restored, for: query) && search.archivePageRevision == revision)
    search.start(query)
    precondition(search.archivePageRevision != revision)
    try await waitForSearch()
    // These moves were local fixtures. A new search must use the server's
    // current scope instead of retaining exclusions from the last search.
    precondition(search.contains(shown, for: query) && search.contains(restored, for: query))
    print("PASS confirmed archive and restore remove stale hits, including late pages, until a fresh search")

    #if !os(Linux)
      let current = Session(id: shown.id, title: "新标题", cwd: root.path, updated: Date(timeIntervalSince1970: 20))
      index.rows = [RecentEntry(current)]
      func metadata(_ path: String, date: Int) -> Session {
        let thread: JSON = ["id": shown.id, "name": "正文标题", "cwd": path, "updatedAt": date]
        let hit = HistorySearch.Hit(thread: thread, body: needle, query: needle, archived: false)!
        return index.session(for: hit)
      }
      let missing = metadata("", date: 10)
      precondition(missing.cwd == root.path && missing.title == current.title && missing.updated == current.updated)
      let newer = metadata("/other", date: 30)
      precondition(newer.cwd == "/other" && newer.title == "正文标题")
      print("PASS opening a body result uses the known project without replacing a newer result")
    #endif
    search.start(.init("hiddenprobe", includeArchived: true, generation: 3))
    try await waitForSearch()
    guard search.pages.count == 2, search.pages.values.allSatisfy({ $0.hits.isEmpty }) else {
      throw Issue("Developer instructions or raw tool output appeared in search results")
    }
    search.stop()
    guard search.query == nil, search.pages.isEmpty, !search.busy else { throw Issue("Search retained snippets") }
    print("PASS local history search 52 active, 1 archived, body-only Unicode, page forward/back, cancellation, hidden text excluded")
    try await testLoadedSearch(in: root)
    try await testArchiveTitles(in: root)
  }

  @MainActor static func testLoadedSearch(in root: URL) async throws {
    @MainActor final class Tabs: HistoryTabSource {
      var archivingID: String?
      var generation = 4
      var tabs = [Chat]()
      func searchIsCurrent(_ generation: Int) -> Bool { generation == self.generation }
      func searchableTabs(for request: HistorySearch.Query) -> [Chat] {
        searchIsCurrent(request.generation) ? tabs : []
      }
    }
    let store = Tabs()
    let needle = "仅在已加载消息中的异步提问"
    let query = HistorySearch.Query(needle, includeArchived: true, generation: store.generation)
    // All three tabs have the same visible text. Only the first belongs
    // to the current account's unarchived list in this temporary home.
    for id in ["019b5e88-5123-751b-8de8-123456780000", "019b5e88-5123-751b-8de8-123456780052",
      UUID().uuidString.lowercased()] {
      let tab = Chat(.codex, Session(id: id, title: "问题", cwd: root.path), root.path)
      tab.lines = [Line(id: id + "/ask", kind: .agent, text: needle + "？\n- 复测\n- 略过")]
      tab.historyReady = true
      store.tabs.append(tab)
    }
    defer { for tab in store.tabs { tab.close() } }
    let current = store.tabs[0]
    var attempts = 0
    let history = HistoryLookup(searchThreads: { rpc, params in
      attempts += 1
      if attempts == 1 { throw Issue("Initial search offline") }
      return try await rpc.call("thread/search", params)
    })
    defer { history.stop() }
    func waitForPage(failure: Bool = false) async throws {
      for _ in 0..<600 where history.busy { try await Task.sleep(for: .milliseconds(50)) }
      guard !history.busy, history.failure == failure else { throw Issue("Unexpected loaded search status") }
    }
    history.start(query, in: store)
    try await waitForPage(failure: true)
    precondition(history.pages.isEmpty && history.displayedPages.isEmpty)
    history.retry(query)
    try await waitForPage()
    let pages = history.displayedPages
    guard history.pages.count == 2, history.pages.values.allSatisfy({ $0.hits.isEmpty }),
      pages[true]?.hits.isEmpty == true, let regular = pages[false], regular.hits.count == 1,
      let hit = regular.hits.first, hit.id == current.sessionID, !hit.archived,
      hit.loaded == .init(tab: current.id, revision: current.revision),
      hit.snippet.contains(needle + "？ - 复测"), history.contains(hit, for: query)
    else { throw Issue("Retry did not isolate the active, account-confirmed tab") }

    store.archivingID = hit.id
    precondition(history.displayedPages[false]?.hits.isEmpty == true && !history.contains(hit, for: query))
    store.archivingID = nil
    precondition(history.contains(hit, for: query))
    current.lines[0].text += "（已更新）"
    precondition(!history.contains(hit, for: query) && history.displayedPages[false]?.hits.isEmpty == true)
    history.start(query, in: store)
    try await waitForPage()
    guard let fresh = history.displayedPages[false]?.hits.first, fresh.snippet.contains("已更新"),
      history.contains(fresh, for: query), !history.contains(hit, for: query)
    else { throw Issue("An outdated excerpt survived a transcript revision") }
    store.generation += 1
    precondition(!history.contains(fresh, for: query) && history.displayedPages[false]?.hits.isEmpty == true)
    print("PASS loaded search retry, scoped tab validation, pending archive, transcript and login changes")
  }

  @MainActor static func testArchiveTitles(in root: URL) async throws {
    let term = "问题 52", fixture = "019b5e88-5123-751b-8de8-123456780052"
    let query = HistorySearch.Query(term, includeArchived: true, generation: 5)
    let shared = UUID().uuidString, last = UUID().uuidString
    func thread(_ id: String) -> JSON { ["id": id, "name": term, "cwd": root.path] }
    var titles = [String](), bodies = [String]()
    var failOnce = true
    let history = HistoryLookup(searchTitles: { rpc, params in
      precondition(params["archived"] as? Bool == true && params["currentAccountOnly"] as? Bool == true)
      precondition(params["searchTerm"] == nil)
      let cursor = params.str("cursor")
      titles.append(cursor)
      switch cursor {
      case "":
        // Start with the CLI's real archived preview. Add synthetic pages
        // without changing the index used by the other history tests.
        let reply = try await rpc.call("thread/list", params)
        let rows = reply.rows("data")
        precondition(rows.map { $0.str("id") } == [fixture])
        return ["data": rows + [thread(shared), thread(shared)], "nextCursor": "titles-2"]
      case "titles-2":
        if failOnce { failOnce = false; throw Issue("Archive titles offline") }
        return ["data": [thread(shared)], "nextCursor": "titles-3"]
      case "titles-3":
        return ["data": [thread(fixture), thread(last)]]
      default: throw Issue("Unexpected title cursor")
      }
    }, searchThreads: { _, params in
      guard params["archived"] as? Bool == true else { return ["data": [JSON]()] }
      let cursor = params.str("cursor")
      bodies.append(cursor)
      let id = cursor.isEmpty ? shared : fixture
      let row: JSON = ["thread": thread(id), "snippet": term + " 的正文"]
      return ["data": [row], "nextCursor": cursor.isEmpty ? "body-2" : ""]
    })
    defer { history.stop() }
    func waitForPage(_ history: HistoryLookup, failure: Bool = false) async throws {
      for _ in 0..<600 where history.busy { try await Task.sleep(for: .milliseconds(50)) }
      guard !history.busy, history.failure == failure else { throw Issue("Unexpected archive title status") }
    }
    let regular = HistorySearch.Query(term, includeArchived: false, generation: 5)
    history.start(regular)
    try await waitForPage(history)
    precondition(titles.isEmpty && bodies.isEmpty && history.displayedPage(.titles) == nil)

    history.start(query)
    try await waitForPage(history)
    guard let body = history.pages[true]?.hits.first, body.bodyMatch, body.id == shared,
      let title = history.displayedPage(.titles)?.hits.first, title.archived, !title.bodyMatch,
      title.id == fixture, history.contains(title, for: query), !history.contains(title, for: regular),
      history.displayedPages[true]?.hits.map(\.id) == [shared, fixture]
    else { throw Issue("Archived titles did not supplement body matches") }
    let revision = history.revision(for: title)
    history.page(.archived, forward: true)
    try await waitForPage(history)
    precondition(history.displayedPages[true]?.hits.map(\.id) == [fixture, shared])
    precondition(!history.contains(title, for: query) && !history.contains(body, for: query))
    precondition(history.number(.titles) == 1 && history.revision(for: title) == revision)
    history.page(.archived, forward: false)
    try await waitForPage(history)
    precondition(history.contains(title, for: query) && history.contains(body, for: query))

    history.page(.titles, forward: true)
    try await waitForPage(history, failure: true)
    precondition(history.number(.titles) == 1 && history.revision(for: title) == revision)
    precondition(history.contains(title, for: query) && history.contains(body, for: query))
    // Success in another section must not clear the failed title move.
    history.page(.archived, forward: true)
    try await waitForPage(history, failure: true)
    precondition(history.number(.archived) == 2 && history.number(.titles) == 1)
    history.page(.archived, forward: false)
    try await waitForPage(history, failure: true)
    precondition(history.contains(title, for: query) && history.revision(for: title) == revision)
    let bodyRevision = history.revision(for: body)
    history.retry(query)
    try await waitForPage(history)
    guard history.number(.titles) == 2, history.revision(for: title) != revision,
      let empty = history.displayedPage(.titles), empty.hits.isEmpty, empty.next == "titles-3"
    else { throw Issue("A duplicate-only title page lost its next cursor") }

    history.page(.titles, forward: true)
    precondition(history.busy)
    history.archiveChanged(fixture, archived: false)
    try await waitForPage(history)
    precondition(history.number(.titles) == 3 && history.number(.archived) == 1)
    precondition(history.displayedPages[true]?.hits.map(\.id) == [shared, last])
    precondition(!history.contains(title, for: query) && history.revision(for: body) == bodyRevision)
    precondition(history.pages[true]?.next == "body-2" && bodies == ["", "body-2", "", "body-2", ""])
    precondition(titles == ["", "titles-2", "titles-2", "titles-3"])
    print("PASS independent archived title and body pages, retry, duplicate precedence and late restore")

    // The first four batches have no matches. No other section can
    // keep the pager visible, and the second page starts at cursor 4.
    var cursors = [String]()
    let sparse = HistoryLookup(searchTitles: { _, params in
      let cursor = params.str("cursor")
      cursors.append(cursor)
      let batch = Int(cursor) ?? 0
      let row: JSON = batch == 5 ? thread(last) : ["id": "other-\(batch)", "name": "无关会话"]
      // The third page cycles inside the batch scan (6 → 7 → 8 → 7).
      return ["data": [row], "nextCursor": batch == 8 ? "7" : String(batch + 1)]
    }, searchThreads: { _, _ in ["data": [JSON]()] })
    defer { sparse.stop() }
    sparse.start(query)
    try await waitForPage(sparse)
    let firstBatch = ["", "1", "2", "3"]
    precondition(cursors == firstBatch && sparse.hasSearchRows && sparse.number(.titles) == 1)
    precondition(sparse.displayedPage(.titles)?.hits.isEmpty == true && sparse.displayedPage(.titles)?.next == "4")
    sparse.page(.titles, forward: true)
    try await waitForPage(sparse)
    guard let result = sparse.displayedPage(.titles)?.hits.first, result.id == last,
      cursors == firstBatch + ["4", "5"], sparse.number(.titles) == 2
    else { throw Issue("Archive title search did not continue after empty batches") }
    let beforeCycle = sparse.revision(for: result)
    sparse.page(.titles, forward: true)
    try await waitForPage(sparse, failure: true)
    precondition(cursors.suffix(3) == ["6", "7", "8"] && sparse.number(.titles) == 2)
    precondition(sparse.contains(result, for: query) && sparse.revision(for: result) == beforeCycle)
    sparse.page(.titles, forward: false)
    try await waitForPage(sparse)
    precondition(Array(cursors.suffix(4)) == firstBatch && sparse.number(.titles) == 1)
    precondition(!sparse.contains(result, for: query) && sparse.displayedPage(.titles)?.next == "4")
    print("PASS sparse archived titles, bounded scan, cycle rejection and back navigation")
  }

  #if !os(Linux)
  @MainActor static func testSidebarLifecycle(in dir: URL) async throws {
    let model = Model()
    model.storage = dir.appendingPathComponent("lifecycle.plist")
    var stalls = 0, malformed = false
    var holdOne = false, repeatCursor = false, heldBack = "", pageRequests = 0
    var timedOut = [RPC]()
    var activateDuringEvent: (@MainActor () -> Void)?
    var cachedDuringPage: (@MainActor (String) -> Void)?
    let index = RecentStore { source, params, timeout in
      // Fault injection leaves the real CLI process running. This is the
      // difference between a stalled pipe on wake and an ordinary EOF.
      if stalls > 0 {
        stalls -= 1
        precondition(source.connected)
        timedOut.append(source)
        throw RPCTimeout(method: "thread/list")
      }
      if malformed {
        malformed = false
        return ["data": [JSON](), "nextCursor": 17]
      }
      if params["includedThreadIds"] != nil || (!source.supportsIncludedThreadIDs && params["cursor"] != nil),
        let activate = activateDuringEvent {
        activateDuringEvent = nil
        for _ in 0..<3 { activate() }
      }
      var result = try await source.call("thread/list", params, timeout: timeout)
      if let cursor = params["cursor"] as? String {
        pageRequests += 1
        if holdOne {
          // The next listing exposes this older thread, as when another
          // client restores it without changing the first fifty entries.
          holdOne = false
          var rows = result.rows("data")
          heldBack = rows.popLast()?.str("id") ?? ""
          guard !rows.isEmpty else { throw Issue("Missing older page") }
          cachedDuringPage?(rows[0].str("id"))
          cachedDuringPage = nil
          rows[0]["cwd"] = "/from-current-page"
          rows[0]["status"] = ["type": "active", "activeFlags": ["waitingOnApproval"]] as JSON
          result["data"] = rows
        }
        if repeatCursor {
          repeatCursor = false
          result["nextCursor"] = cursor
        }
      }
      return result
    }
    var accountChanges = 0
    let changes = index.accountDidChange.sink { accountChanges += 1 }
    defer { changes.cancel() }
    model.setWorkspaceSuspended(true)
    // Start with a synthetic login file while no CLI is running. Removing it
    // must clear quota even without a chat or a running Meter to send events.
    let auth = dir.appendingPathComponent("fixture/auth.json")
    try Data("{}".utf8).write(to: auth, options: .withoutOverwriting)
    model.meter.updated = Date()
    index.start(model, network: true)
    defer {
      index.stop()
      for chat in model.tabs { chat.close() }
    }
    precondition(model.meter.updated != nil && accountChanges == 0)
    try FileManager.default.removeItem(at: auth)
    index.check(active: false)
    precondition(model.meter.updated == nil && !model.meter.loading && !index.loading && accountChanges == 1)
    let generation = index.searchGeneration
    index.check(active: true)
    index.schedule()
    index.refresh()

    // A real, unsent folder draft and three later selections. No prompts are sent.
    model.newChat(in: dir.path)
    guard let draft = model.chat else { throw Issue("No folder draft") }
    func waitForDraft() async throws {
      for _ in 0..<200 where !draft.ready { try await Task.sleep(for: .milliseconds(50)) }
      guard draft.ready, draft.rpc.connected else { throw Issue("Draft connection: " + draft.error) }
    }
    try await waitForDraft()
    draft.setEffort("high")
    for i in 0..<3 {
      let tab = Chat(.codex, nil, dir.appendingPathComponent("folder-\(i)").path)
      tab.opened = true
      model.register(tab)
      model.focus(tab)
      if i == 1 {
        index.check(active: false)
        precondition(draft.ready && draft.rpc.connected)
      }
    }
    draft.running = true
    index.check(active: false)
    precondition(draft.ready && draft.rpc.connected)
    draft.running = false
    draft.requests = [Consent(key: 1, title: "approval", detail: "", no: [:])]
    index.check(active: false)
    precondition(draft.ready && draft.rpc.connected)
    draft.requests = []
    index.check(active: false)
    precondition(!draft.ready && !draft.rpc.connected)
    model.newChat(in: dir.path)
    precondition(model.chat === draft && model.tabs.count == 4)
    try await waitForDraft()
    precondition(draft.sessionID.isEmpty && draft.effort == "high")
    precondition(!index.loading && index.searchGeneration == generation)

    model.setWorkspaceSuspended(false)
    precondition(index.loading)
    for _ in 0..<200 where index.loading { try await Task.sleep(for: .milliseconds(50)) }
    guard !index.loading, !index.rows.isEmpty, index.failure == nil else {
      throw Issue("Index resume: " + (index.failure ?? "missing local history"))
    }
    var lists = 0
    let observer = index.$loading.removeDuplicates().dropFirst().sink { if $0 { lists += 1 } }
    defer { observer.cancel() }
    model.setWorkspaceSuspended(true)
    model.meter.receive("turn/completed", [:])
    index.check(active: true)
    index.refresh()
    precondition(!index.loading)
    model.setWorkspaceSuspended(false)
    precondition(index.loading)
    // Deliver both an in-flight catch-up scan and a late scan of the same
    // revision. Neither should start another list after a successful resume.
    model.meter.localUpdated = Date()
    for _ in 0..<200 where index.loading { try await Task.sleep(for: .milliseconds(50)) }
    model.meter.localUpdated = Date()
    try await Task.sleep(for: .milliseconds(700))
    precondition(!index.loading && index.failure == nil && lists == 1)
    index.refresh()
    model.meter.receive("thread/tokenUsage/updated", [:])
    model.meter.localUpdated = Date()
    for _ in 0..<200 where lists < 3 || index.loading { try await Task.sleep(for: .milliseconds(50)) }
    precondition(!index.loading && index.failure == nil && lists == 3)
    print("PASS hidden sidebar, resume, three warm tabs, running and approval protection, draft reuse")
    print("PASS external logout, one resume list and follow-up for a new log write")

    func settle() async throws {
      for _ in 0..<400 where index.loading { try await Task.sleep(for: .milliseconds(50)) }
      guard !index.loading else { throw Issue("Index did not settle") }
    }
    let badPin = "broken-cache-id"
    let existingPins = index.pins
    let validPin = UUID().uuidString.lowercased()
    index.pins = [badPin, validPin] + existingPins
    index.rows.append(RecentEntry(Session(id: badPin, title: "旧索引", cwd: dir.path)))
    index.refresh()
    try await settle()
    guard index.failure == nil, index.rows.count == 50, index.pins == [badPin, validPin] + existingPins,
      !index.rows.contains(where: { $0.id == badPin }) else { throw Issue("Malformed pin blocked a live refresh") }
    index.pins = existingPins
    print("PASS invalid cached pin does not block the sidebar or erase local pins")
    let after = index.cursor
    precondition(!after.isEmpty)
    malformed = true
    index.refresh(more: true)
    try await settle()
    precondition(index.cursor == after && index.failure != nil)
    holdOne = true
    // Simulate peer pin metadata arriving from disk while the older
    // page is in flight. Only one of these two IDs is on that page.
    var returned = ""
    let pendingPin = UUID().uuidString.lowercased()
    cachedDuringPage = { [weak index] id in
      guard let index else { return }
      returned = id
      for key in [id, pendingPin] {
        index.pins.append(key)
        index.rows.append(RecentEntry(Session(id: key, title: "过期", cwd: "/cached", updated: .distantFuture)))
        precondition(!index.canManage(key))
      }
    }
    index.refresh(more: true)
    try await settle()
    let verified = index.rows.filter { $0.id == returned }
    guard verified.count == 1, verified[0].cwd == "/from-current-page",
      verified[0].status == "waitingOnApproval", index.canManage(returned), !index.canManage(pendingPin)
    else { throw Issue("The older page authorized an unchecked pin or reused its cached directory") }
    index.rows.removeAll { $0.id == pendingPin }
    index.pins = existingPins
    print("PASS paging validates only returned pins and replaces stale paths and approval state")
    let partial = index.rows, pages = pageRequests
    precondition(partial.count == 51 && !heldBack.isEmpty && index.cursor.isEmpty && index.failure == nil)
    repeatCursor = true
    index.refresh()
    try await settle()
    precondition(!repeatCursor && index.rows == partial && index.cursor.isEmpty && index.failure != nil)
    index.refresh()
    try await settle()
    guard pageRequests == pages + 2, index.rows.contains(where: { $0.id == heldBack }) else {
      throw Issue("An exhausted page hid a restored session or fetched beyond the loaded depth")
    }
    print("PASS revisiting the loaded pages finds older restored sessions and rejects a repeated cursor")
    let displayed = Set(index.rows.map(\.id)), chatSource = draft.rpc
    precondition(displayed.count == 52 && index.cursor.isEmpty && index.failure == nil)
    let beforeWake = pageRequests
    activateDuringEvent = { [weak index] in index?.activated() }
    index.schedule()
    for _ in 0..<200 where pageRequests == beforeWake { try await Task.sleep(for: .milliseconds(50)) }
    try await settle()
    guard activateDuringEvent == nil, pageRequests == beforeWake + 1,
      Set(index.rows.map(\.id)) == displayed, index.cursor.isEmpty, index.failure == nil else {
      throw Issue("A fast status update swallowed the pending foreground page refresh")
    }
    print("PASS a foreground refresh during targeted updates revisits the loaded pages")
    draft.running = true
    stalls = 2
    index.refresh()
    try await settle()
    guard let first = timedOut.first, !first.connected, index.failure != nil else {
      throw Issue("A stalled sidebar connection was reused")
    }
    let stalled = index.searchGeneration
    for _ in 0..<20 { index.check(active: true); index.refresh() }
    model.setWorkspaceSuspended(true)
    index.check(active: true, now: .now.advanced(by: .seconds(300)))
    precondition(!index.loading && index.searchGeneration == stalled)
    model.setWorkspaceSuspended(false)
    index.check(active: false, now: .now.advanced(by: .seconds(6)))
    try await settle()
    guard timedOut.count == 2, !timedOut[1].connected, index.failure != nil else {
      throw Issue("First automatic index retry did not retire a second stall")
    }
    let retry = index.searchGeneration
    index.check(active: true, now: .now.advanced(by: .seconds(6)))
    precondition(!index.loading && index.searchGeneration == retry)
    index.check(active: false, now: .now.advanced(by: .seconds(11)))
    try await settle()
    first.onLoss?("late")
    guard index.failure == nil, Set(index.rows.map(\.id)) == displayed, index.cursor.isEmpty, accountChanges == 1,
      chatSource === draft.rpc, chatSource.connected, draft.running else {
      throw Issue("Index recovery lost loaded pages or interrupted the running chat")
    }
    draft.running = false
    print("PASS cursor retry, bounded index reconnect after wake, retained pages and live chat")

    let old = index.rows[0].session
    let manager = Sessions(listArchives: { _, _ in
      ["data": [["id": old.id, "name": old.title, "cwd": old.cwd]], "nextCursor": "old-page"]
    })
    manager.recent = index
    // A peer can begin work after the initial archive checks but before
    // initialize returns. Both kinds of pending request must survive that race.
    let previousStatus = index.rows[0].status
    for state in ["waitingOnApproval", "waitingOnUserInput"] {
      let peer = index.$archivingID.sink { id in
        if id == old.id { index.rows[0].status = state }
      }
      await manager.apply(.init(engine: .codex, operation: .archive), row: old, model: model)
      peer.cancel()
      guard manager.failure?.contains("任务结束") == true, index.archivingID == nil,
        Set(index.rows.map(\.id)) == displayed else {
        throw Issue("Archive ignored \(state) while the CLI initialized")
      }
      index.rows[0].status = previousStatus
    }
    print("PASS pending approval or user input arriving between archive confirmation and dispatch")

    let menuGeneration = index.searchGeneration
    index.toggle(old.id, generation: menuGeneration)
    precondition(index.pins.contains(old.id))
    index.toggle(old.id, generation: menuGeneration)
    precondition(!index.pins.contains(old.id))
    manager.operationNotice = nil
    manager.present(.library, .codex)
    guard let sheet = manager.selection else { throw Issue("Missing archive selection") }
    await manager.load(.codex, generation: sheet.generation)
    precondition(manager.archived.map(\.id) == [old.id] && manager.cursor == "old-page")
    model.setWorkspaceSuspended(true)
    index.restart()
    index.toggle(old.id, generation: menuGeneration)
    precondition(!index.pins.contains(old.id))
    index.accountDidChange.send()
    guard manager.selection == nil, manager.archived.isEmpty, manager.cursor.isEmpty else {
      throw Issue("The archive sheet kept displaying the previous account")
    }
    await manager.apply(sheet, row: old, model: model)
    guard manager.failure?.contains("账号") == true, manager.archived.isEmpty,
      manager.cursor.isEmpty, Set(index.rows.map(\.id)) == displayed else {
      throw Issue("An expired archive sheet was allowed to restore a thread")
    }
    await manager.load(.codex, generation: sheet.generation)
    precondition(manager.failure != nil && manager.archived.isEmpty && !index.loading)
    print("PASS stale pin menu ignored, account change dismisses old archives before restore or paging")
  }
  @MainActor static func testScopeChanges() {
    let index = RecentStore()
    let tab = Chat(.codex, Session(id: "demo", title: "fixture", cwd: "/tmp"), "/tmp")
    tab.running = true
    tab.activeTurn = "t"
    index.observe([tab])
    var updates = 0
    let token = index.objectWillChange.sink { updates += 1 }
    defer { token.cancel(); tab.close(); index.stop() }
    tab.draft = "先写"
    tab.draft += "下一轮"
    precondition(updates == 1)
    tab.draft = ""
    tab.photos = [Attachment(data: Data([1]))]
    tab.photos.append(Attachment(data: Data([2])))
    tab.photos.removeAll()
    precondition(updates == 4)
    tab.enqueueImageImport {}
    tab.cancelImageImports()
    precondition(updates == 6)
    for id in ["first", "second"] {
      tab.event("item/commandExecution/requestApproval",
        ["threadId": "demo", "turnId": "t", "command": "swift test"], id)
    }
    precondition(updates == 7)
    for id in ["first", "second"] {
      tab.event("serverRequest/resolved", ["threadId": "demo", "requestId": id], nil)
    }
    precondition(updates == 8)
    index.observe([])
    let closed = updates
    tab.draft = "已关闭"
    precondition(updates == closed)
    print("PASS sidebar updates only when requests or draft fields become empty or nonempty")
  }
  @MainActor static func testRowDirectories(in dir: URL) throws {
    let model = Model(), index = RecentStore(), sessions = Sessions()
    model.storage = dir.appendingPathComponent("row-folders.plist")
    index.start(model, network: false)
    defer {
      // This synchronous fixture must not start a CLI for the newly selected tab.
      index.stop()
      model.pendingSave?.cancel()
      for chat in model.tabs { chat.close() }
    }
    func row(_ item: RecentEntry, tab: Chat? = nil, generation: Int? = nil) -> RecentRow {
      RecentRow(item: RecentRow.displayed(item, in: tab), query: index.query, generation: generation,
        isSearchResult: false, chat: tab, selected: false, pinned: false, unread: false,
        store: index, sessions: sessions, model: model)
    }
    let old = RecentEntry(Session(id: "one", title: "Same name", cwd: dir.path + "/source"))
    var latest = old
    latest.cwd = dir.path + "/other"
    index.rows = [old]
    let delayed = row(old)
    index.merge([latest], more: false)
    precondition(delayed.menuDirectory == nil && row(latest, generation: 7).menuDirectory == nil)

    let tab = Chat(.codex, old.session, old.cwd)
    tab.draft = "尚未发送"
    model.register(tab)
    let active = row(latest, tab: tab)
    var pendingDraft = active
    pendingDraft.filter = .drafts
    tab.draft = ""
    pendingDraft.select()
    guard model.chat == nil else { throw Issue("Selected a draft after it was cleared") }
    tab.draft = "尚未发送"
    active.select()
    guard model.chat === tab, active.menuDirectory == old.cwd, active.item.cwd == tab.cwd,
      index.rows.first?.cwd == latest.cwd, tab.draft == "尚未发送"
    else { throw Issue("Sidebar and open draft disagree about their working directory") }
    tab.draft = ""
    model.dismiss(tab)
    guard active.menuDirectory == nil, row(latest).menuDirectory == latest.cwd else {
      throw Issue("A closed tab retained its directory actions")
    }
    delayed.select()
    guard model.chat?.cwd == latest.cwd else { throw Issue("A stale click opened the former directory") }

    // A refreshed result may have left the current filter before the click.
    let running = RecentEntry(Session(id: "run", title: "搜索测试", cwd: dir.path + "/alpha  beta"), status: "active")
    index.rows = [running]
    index.query = "搜索测试"
    var pending = row(running)
    pending.filter = .running
    index.rows[0].status = ""
    pending.select()
    guard model.chat?.sessionID == latest.id else { throw Issue("Opened a stale running result") }
    index.rows[0].status = "waitingOnUserInput"
    var waiting = row(index.rows[0])
    waiting.filter = .waiting
    index.rows[0].status = "active"
    waiting.select()
    guard model.chat?.sessionID == latest.id else { throw Issue("Opened an already answered result") }
    index.query = "  /alpha  beta\r\n"
    row(running).select()
    guard model.chat?.sessionID == running.id else { throw Issue("Pasted path failed to open") }
    index.query = ""

    var variant = RecentEntry(Session(id: "two", title: "Same name", cwd: dir.path + "/é"))
    index.rows = [variant]
    let menu = row(variant)
    variant.cwd = dir.path + "/e\u{301}"
    index.merge([variant], more: false)
    precondition(menu.menuDirectory == nil)
    for path in ["", "relative", "/invalid\0tail"] {
      variant.cwd = path
      index.rows = [variant]
      precondition(row(variant).menuDirectory == nil && RecentRow.canOpen(variant, in: model) == path.isEmpty)
    }
    print("PASS working directories follow open drafts, closed tabs and stale folder menus")
  }

  @MainActor static func testRecentCache(in dir: URL) throws {
    let first = RecentEntry(Session(id: "first", title: "会话-é", cwd: dir.path + "/é"))
    let next = RecentEntry(Session(id: "会话-e\u{301}", title: "会话-e\u{301}", cwd: dir.path + "/e\u{301}",
      updated: Date(timeIntervalSince1970: 1234.125)))
    let cache = RecentCache(rows: [first, next], pins: [next.id])
    var changed = cache
    changed.rows[1].cwd = first.cwd
    precondition(changed != cache && RecentCache(rows: cache.rows, pins: [first.title]) != cache)

    let url = dir.appendingPathComponent("exact-index.plist")
    let bytes = try cache.encoded()
    precondition(bytes.starts(with: Data("bplist00".utf8)))
    try bytes.write(to: url)
    let index = RecentStore()
    index.restore(url)
    guard index.rows == cache.rows, index.pins.elementsEqual(cache.pins, by: SourceText.identical),
      index.rows[1].cwd.utf8.elementsEqual(next.cwd.utf8),
      index.rows[1].title.utf8.elementsEqual(next.title.utf8),
      index.rows[1].id.utf8.elementsEqual(next.id.utf8)
    else { throw Issue("Recent index merged distinct project paths or metadata") }
    print("PASS exact cached project paths, titles, IDs, pins and fractional timestamps")
  }

  @MainActor static func testPinPersistence(in dir: URL) async throws {
    let a = Session(id: "A", title: "First", cwd: dir.path)
    let b = Session(id: "B", title: "Second", cwd: dir.path)
    let c = Session(id: "C", title: "Third", cwd: dir.path)
    let rows = [RecentEntry(a), RecentEntry(b), RecentEntry(c)]
    let file = dir.appendingPathComponent("pins.plist")
    let other = dir.appendingPathComponent("other.plist")
    let hold = dir.appendingPathComponent("hold.plist")
    let fm = FileManager.default
    func load(_ url: URL) -> RecentStore {
      let index = RecentStore()
      index.restore(url)
      if index.rows.isEmpty { index.rows = rows }
      return index
    }
    // Include both the file operation and the queued main-actor callback.
    func waitForWrites() async {
      await withCheckedContinuation { done in
        RecentCache.Writer.queue.async { DispatchQueue.main.async { done.resume() } }
      }
    }
    func refresh(_ index: RecentStore) async {
      // Re-publish the same metadata without changing any pin.
      index.didChange(.rename, row: a)
      await waitForWrites()
    }
    func permissions(_ url: URL) throws -> Int? {
      (try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
    }
    let owner = load(file), idle = load(file)
    owner.toggle(a.id)
    await refresh(idle)
    guard idle.pins == [a.id], load(file).pins == idle.pins, try permissions(file) == 0o600 else {
      throw Issue("An idle refresh lost another instance's pin")
    }

    try fm.moveItem(at: file, to: hold)
    try fm.createDirectory(at: file, withIntermediateDirectories: false)
    let missed = load(file)
    owner.toggle(b.id)
    await waitForWrites()
    try fm.removeItem(at: file)
    try fm.moveItem(at: hold, to: file)
    await refresh(owner)
    await refresh(missed)
    guard missed.pins == [b.id, a.id], load(file).pins == missed.pins else {
      throw Issue("Identical refresh failed to recover from a transient cache read or write failure")
    }

    // Interleave explicit pin edits with a peer that only knows about A.
    idle.toggle(c.id)
    owner.toggle(a.id)
    await waitForWrites()
    precondition(load(file).pins == [c.id, b.id])
    owner.didChange(.archive, row: b)
    idle.toggle(c.id)
    idle.didChange(.library, row: b)
    await waitForWrites()
    precondition(load(file).pins.isEmpty && idle.pins.isEmpty)

    // A refresh queued while a pin is being written must not reapply it
    // after another instance confirms an archive.
    let first = load(file), second = load(file)
    first.toggle(b.id)
    second.didChange(.archive, row: b)
    first.didChange(.rename, row: Session(id: a.id, title: "Updated", cwd: a.cwd))
    await waitForWrites()
    guard load(file).pins.isEmpty else { throw Issue("An older edit undid a later archive") }

    // The peer pinned a session on a page the idle instance never loaded.
    let paged = dir.appendingPathComponent("paged.plist")
    let many = (0...53).map { RecentEntry(Session(id: "entry-\($0)", title: "Title \($0)", cwd: dir.path)) }
    let full = load(paged), partial = load(paged)
    full.rows = many
    partial.rows = Array(many.prefix(50))
    let older = many[51]
    full.toggle(older.id)
    await refresh(partial)
    let offline = load(paged)
    guard offline.pins == [older.id], offline.rows.count == 51, offline.rows.last == older else {
      throw Issue("A peer's pin was left without the offline session metadata")
    }
    for turn in 1...3 {
      partial.didChange(.rename, row: Session(id: many[0].id, title: "Refresh \(turn)", cwd: dir.path))
      await waitForWrites()
      let again = load(paged)
      guard partial.rows.contains(older), again.pins == [older.id], again.rows.last == older else {
        throw Issue("Repeated metadata saves dropped a peer's pin")
      }
    }
    let firstPage = RecentStore()
    firstPage.rows = Array(many.prefix(50))
    firstPage.restore(paged)
    precondition(firstPage.pins == [older.id])
    for turn in 1...2 {
      firstPage.rows = Array(many.prefix(50))
      firstPage.didChange(.rename, row: Session(id: many[0].id, title: "Only first page \(turn)", cwd: dir.path))
      await waitForWrites()
      guard load(paged).rows.last == older else {
        throw Issue("A pending second page lost a previously known pin")
      }
    }
    full.toggle(older.id)
    partial.didChange(.rename, row: Session(id: many[0].id, title: "New title", cwd: dir.path))
    await waitForWrites()
    guard load(paged).pins.isEmpty, load(paged).rows.count == 50 else {
      throw Issue("An unpinned session was retained as a peer's offline pin")
    }
    full.toggle(older.id)
    let archived = load(paged)
    await refresh(archived)
    guard load(paged).pins == [older.id] else { throw Issue("A peer could not pin an older page") }
    full.didChange(.archive, row: older.session)
    archived.didChange(.rename, row: Session(id: many[1].id, title: "Changed", cwd: dir.path))
    await waitForWrites()
    guard load(paged).pins.isEmpty, !load(paged).rows.contains(older) else {
      throw Issue("A confirmed archive was restored from a stale peer")
    }

    let hidden = dir.appendingPathComponent("omitted.plist")
    let snapshot = RecentCache(rows: [older], pins: [older.id])
    try snapshot.encoded().write(to: hidden)
    var page = snapshot
    page.rows = Array(many.prefix(50))
    try RecentCache.Writer.queue.sync {
      _ = try RecentCache.Writer().save(page, to: hidden, editing: nil, excluding: [older.id])
    }
    guard !load(hidden).rows.contains(older) else { throw Issue("Revived a verified server omission") }

    let peer = load(other)
    peer.toggle(c.id)
    await waitForWrites()
    idle.toggle(a.id)
    idle.rows = []
    idle.restore(other)
    idle.toggle(b.id)
    idle.rows = []
    idle.restore(file)
    await refresh(idle)
    guard idle.pins == [a.id], load(file).pins == [a.id], load(other).pins == [b.id, c.id] else {
      throw Issue("Late cache writes crossed account boundaries")
    }

    let huge = dir.appendingPathComponent("oversized.plist")
    let size = RecentCache.byteLimit + 1
    try Data().write(to: huge)
    let stream = try FileHandle(forWritingTo: huge)
    try stream.truncate(atOffset: UInt64(size))
    try stream.close()
    let oversized = load(huge)
    await refresh(oversized)
    func length(_ url: URL) throws -> Int? {
      (try fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue
    }
    guard try length(huge) == size else { throw Issue("An idle list replaced an oversized index") }
    oversized.toggle(a.id)
    await waitForWrites()
    let largeCopies = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
      .filter { $0.lastPathComponent.hasPrefix("oversized.recovery-") }
    guard largeCopies.count == 1, try length(largeCopies[0]) == size,
      try permissions(largeCopies[0]) == 0o600, load(huge).pins == [a.id]
    else { throw Issue("Oversized pin recovery did not retain the original file") }
    var largeRow = rows[0]
    largeRow.cwd = String(repeating: "x", count: size)
    do {
      _ = try RecentCache(rows: [largeRow], pins: []).encoded()
      throw Issue("Wrote an index larger than the reader accepts")
    } catch CocoaError.propertyListWriteInvalid {}

    let corrupt = Data("damaged pin file".utf8)
    try corrupt.write(to: file)
    let repaired = load(file)
    await refresh(repaired)
    guard try Data(contentsOf: file) == corrupt else { throw Issue("An idle list overwrote unreadable pins") }
    repaired.toggle(b.id)
    await waitForWrites()
    let copies = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
      .filter { $0.lastPathComponent.hasPrefix("pins.recovery-") }
    guard copies.count == 1, try Data(contentsOf: copies[0]) == corrupt,
      try permissions(copies[0]) == 0o600, try permissions(file) == 0o600, load(file).pins == [b.id]
    else { throw Issue("An explicit pin could not safely recover a damaged cache") }
    try fm.removeItem(at: file)
    try fm.createSymbolicLink(at: file, withDestinationURL: other)
    let redirected = load(file)
    precondition(redirected.pins.isEmpty)
    redirected.toggle(a.id)
    await waitForWrites()
    guard try fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType == .typeSymbolicLink,
      load(other).pins == [b.id, c.id] else { throw Issue("A cache followed another account's file") }
    print("PASS pin recovery, peer refresh, archive, unpin, account changes and private backup")
  }

  // Exercise the buttons after LazyVStack moves the same session between
  // sections. Calling store.toggle directly misses stale row actions.
  @MainActor static func testPinClicks(in dir: URL) async throws {
    let model = Model(), store = RecentStore()
    model.storage = dir.appendingPathComponent("pin-window.plist")
    let file = dir.appendingPathComponent("pin-clicks.plist")
    let rows = ["Current", "Long session title for the pin button"].enumerated().map {
      Session(id: "pin-\($0.offset)", title: $0.element, cwd: dir.path)
    }
    model.snapshots[.codex] = Snapshot(info: "fixture", canList: true, sessions: rows)
    let chats = rows.map { row in
      let chat = Chat(.codex, row, dir.path)
      chat.opened = true
      chat.ready = true
      chat.historyReady = true
      model.register(chat)
      return chat
    }
    model.focus(chats[0])
    store.restore(file)
    let host = NSHostingView(rootView: Desk(model: model, index: store))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 990, height: 640),
      styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    window.contentView = host
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    window.acceptsMouseMovedEvents = true
    window.orderFront(nil)
    defer { window.orderOut(nil); store.stop(); chats.forEach { $0.close() } }

    func visibleRow(_ node: NSView, _ id: UUID) -> NSView? {
      if node.isHidden { return nil }
      if node.identifier?.rawValue == "Tandem.Tab.\(id)", node.visibleRect.height > 20 { return node }
      for child in node.subviews { if let row = visibleRow(child, id) { return row } }
      return nil
    }
    func send(_ type: NSEvent.EventType, at point: NSPoint) {
      window.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1, pressure: 1)!)
    }
    try await Task.sleep(for: .milliseconds(400))
    for target in [chats[1], chats[0]] {
      for pinned in [true, false] {
        host.layoutSubtreeIfNeeded()
        guard let row = visibleRow(host, target.id) else { throw Issue("Missing pin target") }
        let bounds = row.convert(row.bounds, to: nil)
        let point = NSPoint(x: bounds.maxX - 37, y: bounds.midY)
        send(.mouseMoved, at: point)
        try await Task.sleep(for: .milliseconds(120))
        send(.leftMouseDown, at: point)
        send(.leftMouseUp, at: point)
        try await Task.sleep(for: .milliseconds(180))
        let expected = pinned ? [target.sessionID] : []
        guard store.pins == expected, model.chat === chats[0], window.attachedSheet == nil
        else { throw Issue("Pin click failed or triggered another sidebar action") }
      }
    }
    await withCheckedContinuation { done in
      RecentCache.Writer.queue.async { DispatchQueue.main.async { done.resume() } }
    }
    guard try RecentCache.read(file)?.pins.isEmpty == true else { throw Issue("Unpin was not saved") }
    print("PASS pin and unpin selected and background rows without switching sessions")
  }

  @MainActor static func runNative(in dir: URL, root: URL) async throws {
    let suite = ProcessInfo.processInfo.environment["TANDEM_CI_SUITE"]
    let functional = suite == "functional"
    let performance = suite == "performance"
    if !performance {
      try testRecentCache(in: dir)
      testScopeChanges()
      try testRowDirectories(in: dir)
      try await testPinPersistence(in: dir)
      try await testPinClicks(in: dir)
      try await testHistorySearch(in: root)
      try await testSidebarLifecycle(in: dir)
    }
    let model = Model()
    model.storage = dir.appendingPathComponent("test.plist")
    UserDefaults.standard.set(1, forKey: "Tandem.recents.visibility")
    let rows = (0..<50).map {
      Session(
        id: "sample-\($0)",
        title: ["优化聊天页面与附件", "整理本周开发笔记", "修复长对话中的滚动偏移", "更新首页交互", "研究原生应用"][min($0, 4)]
          + ($0 > 4 ? " · \($0)" : ""), cwd: dir.path,
        updated: Date(timeIntervalSince1970: Double(1000 - $0)))
    }
    model.snapshots[.codex] = Snapshot(info: "fixture", canList: true, sessions: rows)
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: 400, pixelsHigh: 280, bitsPerSample: 8, samplesPerPixel: 4,
      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.systemTeal.setFill()
    NSRect(x: 0, y: 0, width: 400, height: 280).fill()
    NSGraphicsContext.restoreGraphicsState()
    let image = Attachment(data: rep.representation(using: .png, properties: [:])!)
    let chats = rows.prefix(5).map { row in
      let c = Chat(.codex, row, dir.path)
      c.opened = true
      c.ready = true
      c.draft = "中文草稿 " + row.id
      c.photos = [image]
      c.selected = "fixture"
      c.manualEffort = true
      c.effort = "high"
      for i in 0..<65 {
        c.lines.append(
          Line(id: "\(row.id)/u\(i)", kind: .user, text: "检查渲染效果 \(i)", photos: [image]))
        c.lines.append(
          Line(
            id: "\(row.id)/r\(i)", kind: .agent,
            text:
              "### \(row.title)\n\n第 \(i) 次长对话测试。\n\n| 指标 | 结果 |\n| --- | --- |\n| 渲染 | 正常 |\n\n```swift\nlet value = \(i)\n```"
          ))
      }
      model.register(c)
      return c
    }
    func now() -> Double { CACurrentMediaTime() * 1000 }
    model.focus(chats[0])
    let start = now()
    let w = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1150, height: 720),
      styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    w.titlebarAppearsTransparent = true
    w.titleVisibility = .hidden
    let index = RecentStore()
    let host = NSHostingView(rootView: Desk(model: model, index: index))
    w.contentView = host
    w.alphaValue = 0
    w.makeKeyAndOrderFront(nil)
    NSApp.activate()
    func feed(_ v: NSView) -> FeedScroll? {
      if v.isHidden { return nil }
      if let f = v as? FeedScroll { return f }
      for child in v.subviews { if let f = feed(child) { return f } }
      return nil
    }
    func draw() {
      host.layoutSubtreeIfNeeded()
      host.displayIfNeeded()
    }
    draw()
    print("cold window", now() - start)
    try await Task.sleep(for: .milliseconds(650))
    func snap(_ name: String) throws {
      draw()
      let r = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
      host.cacheDisplay(in: host.bounds, to: r)
      try r.representation(using: .png, properties: [:])!.write(
        to: dir.appendingPathComponent(name + ".png"))
    }
    try snap("recent")
    var times = [Double]()
    var misses = 0
    var crossed = 0
    var overlaps = 0
    let begin = now()
    let cpu = clock()
    // Both paths finish on chats[0] before the eviction and anchor checks.
    for k in 0..<(functional ? 6 : 102) {
      let c = chats[(k + 1) % 3]
      let t = now()
      model.focus(c)
      draw()
      if k >= 2 { times.append(now() - t) }
      if let f = feed(host) {
        if f.chat !== c || f.visibleIDs.contains(where: { !$0.contains(c.sessionID) }) {
          crossed += 1
        }
        if f.visibleIDs.isEmpty { misses += 1 }
        let cells = f.documentView!.subviews.filter { $0.frame.intersects(f.contentView.bounds) }
          .sorted { $0.frame.minY < $1.frame.minY }
        if zip(cells, cells.dropFirst()).contains(where: { $0.frame.maxY > $1.frame.minY }) {
          overlaps += 1
        }
      } else {
        misses += 1
      }
      try await Task.sleep(for: .milliseconds(14))
    }
    if !functional {
      var mem = rusage()
      getrusage(RUSAGE_SELF, &mem)
      print(
        "hot", times.sorted()[49], times.sorted()[94], times.sorted()[98], "ms; wall ms",
        now() - begin, "cpu ms", Double(clock() - cpu) / 1000, "peak MiB", mem.ru_maxrss / 1_048_576,
        "blank", misses, "wrong", crossed, "overlap", overlaps)
    }
    let f = feed(host)!
    f.contentView.scroll(to: NSPoint(x: 0, y: f.maximum - 940))
    f.reflectScrolledClipView(f.contentView)
    draw()
    guard let mark = f.reading else { throw Issue("Missing pre-eviction anchor") }
    for c in chats.dropFirst() {
      model.focus(c)
      draw()
      try await Task.sleep(for: .milliseconds(95))
    }
    let t = now()
    model.focus(chats[0])
    draw()
    print("evicted", now() - t, mark as Any, feed(host)?.reading as Any)
    try await Task.sleep(for: .milliseconds(220))
    guard let recovered = feed(host)?.reading, recovered.id == mark.id,
      abs(mark.offset - recovered.offset) < 2 else { throw Issue("Lost reading anchor after eviction") }
    print("anchor", recovered.id == mark.id, abs(mark.offset - recovered.offset))
    precondition(
      chats.allSatisfy {
        $0.draft == "中文草稿 " + $0.sessionID && $0.photos.count == 1 && $0.effort == "high"
      })
    let file = dir.appendingPathComponent("mock.plist")
    try PropertyListEncoder().encode(RecentCache(rows: rows.map { RecentEntry($0) }, pins: []))
      .write(to: file)
    index.rows = []
    draw()
    let before = now()
    index.restore(file)
    let decode = now() - before
    draw()
    print("index decode", decode, index.rows.count, "cached sidebar", now() - before)
    precondition(index.rows.count == 50)
    func click(_ x: CGFloat, _ y: CGFloat, _ count: Int = 1) async throws {
      let pt = NSPoint(x: x, y: host.bounds.height - y)
      for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        w.sendEvent(
          NSEvent.mouseEvent(
            with: type, location: pt, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
            context: nil, eventNumber: 0, clickCount: count, pressure: 1)!)
      }
      try await Task.sleep(for: .milliseconds(22))
      draw()
    }
    @MainActor func checkClicks(_ count: Int) async throws {
      for i in 0..<count {
        let k = (i + 1) % 3
        try await click(85, 174 + CGFloat(k * 33))
        if model.chat !== chats[k] || feed(host)?.chat !== chats[k]
          || feed(host)?.visibleIDs.isEmpty != false
        {
          print("click failed", i, model.chat?.sessionID ?? "nil")
          try snap("fail")
          exit(7)
        }
      }
      print("PASS", count, "clicks")
    }
    if performance {
      // Let the restored sidebar settle without running the input/UI fixtures.
      try await Task.sleep(for: .milliseconds(100))
      draw()
      try await checkClicks(100)
      w.orderOut(nil)
      if misses + crossed + overlaps > 0 { exit(3) }
      return
    }
    func input(_ v: NSView) -> MessageView? {
      if v.isHidden { return nil }
      if let e = v as? MessageView { return e }
      for child in v.subviews { if let e = input(child) { return e } }
      return nil
    }
    guard let e = input(host), e.chat === chats[0] else { exit(5) }
    w.makeFirstResponder(e)
    e.setMarkedText(
      "中文输入", selectedRange: NSRange(location: 4, length: 0),
      replacementRange: NSRange(location: e.string.utf16.count, length: 0))
    for i in 0..<20 {
      chats[2].lines.append(Line(id: "sample-2/update-\(i)", kind: .agent, text: "后台输出"))
      try await Task.sleep(for: .milliseconds(8))
    }
    draw()
    print(
      "marked", e.hasMarkedText(), e.string.hasSuffix("中文输入"), "anchor",
      feed(host)?.reading?.id == mark.id)
    guard e.hasMarkedText(), e.string.hasSuffix("中文输入"), feed(host)?.reading?.id == mark.id else {
      exit(6)
    }
    e.unmarkText()
    e.didChangeText()
    let started = ContinuousClock.now
    var timer = NoticeTimer()
    timer.update(paused: false, at: started)
    precondition(timer.deadline == started.advanced(by: .seconds(8)))
    timer.update(paused: true, at: started.advanced(by: .seconds(3)))
    precondition(timer.deadline == nil && timer.remaining == .seconds(5))
    timer.update(paused: false, at: started.advanced(by: .seconds(40)))
    precondition(timer.deadline == started.advanced(by: .seconds(45)))

    // Use the actual pill bounds so the test works with a tall draft and the scroll-to-bottom button.
    func banner(_ view: NSView) -> NSView? {
      if view.isHidden { return nil }
      if view.identifier?.rawValue == "notice.pill" { return view }
      for child in view.subviews { if let found = banner(child) { return found } }
      return nil
    }
    let replies = chats[1...3].map {
      RecentStore.Notice(chatID: $0.id, title: $0.title, result: .init(status: "completed"))
    }
    let failure = RecentStore.Notice(chatID: chats[4].id, title: chats[4].title, result: .init(status: "failed"))
    precondition(RecentStore.noticeGroup(replies + [failure]).map(\.id) == [failure.id])
    let newer = RecentStore.Notice(chatID: chats[1].id, title: chats[1].title, result: .init(status: "completed"))
    index.notices = [newer, replies[1]]
    index.dismissNotices(replies)
    precondition(index.notices.map(\.id) == [newer.id])
    index.notices = []
    try await Task.sleep(for: .milliseconds(270))
    draw()
    guard let visible = feed(host) else { exit(5) }
    let center = visible.convert(visible.bounds, to: nil).midX
    let draftRect = e.convert(e.bounds, to: nil)
    for count in [1, 3] {
      index.notices = Array(replies.prefix(count))
      try await Task.sleep(for: .milliseconds(300))
      try snap("notice-\(count)")
      guard let pill = banner(host) else { throw Issue("Missing completion notice") }
      let rect = pill.convert(pill.bounds, to: nil)
      guard abs(rect.midX - center) <= 2, rect.minY > draftRect.maxY, e.convert(e.bounds, to: nil) == draftRect
      else { throw Issue("Notice overlapped or moved the composer") }
      try await click(rect.maxX - 17, host.bounds.height - rect.midY)
      guard index.notices.isEmpty, model.chat === chats[0] else { throw Issue("Notice dismissal failed") }
      try await Task.sleep(for: .milliseconds(220))
    }
    print("PASS notice timing, grouping, placement and dismissal")
    let current = chats[0], other = chats[1]
    index.notices = [current, other].map {
      .init(chatID: $0.id, title: $0.title, result: .init(status: "completed"))
    }
    index.unread = [current.sessionID, other.sessionID]
    model.alerts = [other.id: "回复完成"]
    model.didReadChat.send(current)
    precondition(index.notices.count == 2 && index.unread == [other.sessionID])
    model.alerts[current.id] = "回复完成"
    model.didReadChat.send(current)
    precondition(index.notices.map(\.chatID) == [other.id])
    index.unread.insert(current.sessionID)
    index.query = "整理"
    guard !index.openNotice(UUID()), model.alerts.count == 2, index.query == "整理",
      index.openNotice(current.id), model.chat === current, index.query.isEmpty
    else { throw Issue("Stale or current notice misrouted") }
    precondition(index.unread == [other.sessionID] && model.alerts == [other.id: "回复完成"])
    index.choose(RecentEntry(rows[1]), tab: other)
    precondition(model.chat === other && index.notices.isEmpty && index.unread.isEmpty && model.alerts.isEmpty)
    model.focus(current)
    index.unread.insert(other.sessionID)
    precondition(index.isUnread(other.sessionID, tab: other, alerts: [:]))
    let agy = Chat(.agy, rows[1], dir.path)
    precondition(!index.isUnread(other.sessionID, tab: agy, alerts: [:]))
    precondition(index.isUnread(other.sessionID, tab: agy, alerts: [agy.id: "回复完成"]))
    index.query = "整理"
    guard index.openNotice(other.id), model.chat === other, index.query.isEmpty, index.unread.isEmpty
    else { throw Issue("Notification left a pending search behind") }
    model.focus(current)
    print("PASS notice routing, foreground banner and per-chat unread state")
    let expandedWidth = feed(host)!.bounds.width
    for collapsed in [true, false] {
      try await click(collapsed ? 248 : 108, collapsed ? 68 : 26)
      try await Task.sleep(for: .milliseconds(250))
      draw()
      guard let active = feed(host), active.chat === chats[0],
        !active.visibleIDs.isEmpty, (active.bounds.width > expandedWidth) == collapsed
      else { print("sidebar toggle failed", collapsed); exit(11) }
      try snap(collapsed ? "collapsed" : "expanded")
    }
    print("PASS sidebar header collapse and glass expansion")
    // Both counts leave chats[1] active for the following UI checks.
    try await checkClicks(functional ? 4 : 100)
    for x in [231, 267] {
      try await click(CGFloat(x), 16)
      precondition(model.chat === chats[1])
    }
    for (inset, name) in [(128, "activity"), (54, "files"), (54, "closed")] {
      try await click(host.bounds.width - CGFloat(inset), 26)
      try await Task.sleep(for: .milliseconds(450))
      try snap(name)
      precondition(model.chat === chats[1])
    }
    try await click(340, 18)
    precondition(model.chat === chats[1] && feed(host)?.chat === chats[1])
    try snap("title-stays")
    print("PASS title preserves selection")
    for (key, code, target) in [("[", 33, chats[0]), ("]", 30, chats[1])] {
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
        context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false,
        keyCode: UInt16(code))!
      let handled = w.performKeyEquivalent(with: event)
      try await Task.sleep(for: .milliseconds(100))
      draw()
      guard model.chat === target && feed(host)?.chat === target else {
        print("shortcut failed", key, handled, model.chat?.sessionID ?? "nil")
        exit(18)
      }
    }
    print("PASS keyboard navigation")
    guard let activeFeed = feed(host), activeFeed.chat === chats[1] else { exit(20) }
    activeFeed.contentView.scroll(to: NSPoint(x: 0, y: activeFeed.maximum - 950))
    activeFeed.reflectScrolledClipView(activeFeed.contentView)
    draw()
    try await Task.sleep(for: .milliseconds(100))
    let draft = chats[1].draft
    guard activeFeed.reading != nil else { exit(20) }
    let arrow = "\u{F701}"
    let latest = NSEvent.keyEvent(with: .keyDown, location: .zero,
      modifierFlags: [.option, .command, .function, .numericPad],
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
      context: nil, characters: arrow, charactersIgnoringModifiers: arrow, isARepeat: false,
      keyCode: 125)!
    let jumped = w.performKeyEquivalent(with: latest)
    try await Task.sleep(for: .milliseconds(100))
    draw()
    guard jumped, activeFeed.reading == nil, abs(activeFeed.y - activeFeed.maximum) < 1,
      model.chat === chats[1], chats[1].draft == draft, chats[0].draft.hasSuffix("中文输入")
    else { print("return shortcut failed", jumped, activeFeed.maximum - activeFeed.y); exit(20) }
    print("PASS return shortcut targets visible conversation, keeps drafts")
    try await click(218, 68)
    try snap("search")
    guard let field = w.firstResponder as? NSTextView, field.isFieldEditor else {
      print("missing search editor", w.isKeyWindow)
      exit(14)
    }
    precondition(!MessageView.automaticFocusAllowed(in: w))
    let missing = "不存在的会话"
    field.insertText(missing, replacementRange: NSRange(location: 0, length: 0))
    try await Task.sleep(for: .milliseconds(90))
    guard index.query == missing else { exit(15) }
    w.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
      timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
      context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!)
    try await Task.sleep(for: .milliseconds(90))
    guard index.query == missing, model.chat === chats[1],
      let active = w.firstResponder as? NSTextView, active.isFieldEditor
    else { print("empty search submitted or lost focus"); exit(19) }
    active.insertText("开发笔记", replacementRange: NSRange(location: 0, length: active.string.utf16.count))
    try await Task.sleep(for: .milliseconds(90))
    guard index.query == "开发笔记" else { exit(15) }
    try snap("filtered")
    try await click(218, 68)
    guard index.query.isEmpty, (w.firstResponder as? MessageView)?.chat === chats[1] else {
      print("composer not restored", index.query, w.isKeyWindow, w.firstResponder as Any)
      try snap("focus-failed")
      exit(16)
    }
    print("PASS empty search retains focus, closing search restores the composer")
    for width in [980, 1300, 760, 895, 1150] {
      w.setContentSize(NSSize(width: width, height: 720))
      try await Task.sleep(for: .milliseconds(90))
      draw()
      if width == 760 { try snap("compact") }
      guard feed(host)?.chat === chats[1], feed(host)?.visibleIDs.isEmpty == false else { exit(8) }
    }
    try await click(70, 106)
    for _ in 0..<100 where model.projectCheck.pending || model.chat?.sessionID.isEmpty != true
      || model.chat?.ready != true { try await Task.sleep(for: .milliseconds(40)) }
    try snap("new-home")
    guard let blank = model.chat, blank.sessionID.isEmpty, blank.cwd == NSHomeDirectory(),
      blank.ready, blank.error.isEmpty, blank.lines.isEmpty, w.attachedSheet == nil else {
      print("new conversation failed", model.chat?.error ?? "no chat")
      exit(17)
    }
    model.focus(chats[1])
    model.dismiss(blank)
    try await Task.sleep(for: .milliseconds(120))
    try await click(90, 207)
    try await click(90, 207, 2)
    try await Task.sleep(for: .milliseconds(330))
    print("double click rename", w.attachedSheet != nil)
    if w.attachedSheet == nil { exit(10) }
    w.orderOut(nil)
    if misses + crossed + overlaps > 0 { exit(3) }
  }
  #endif
}
