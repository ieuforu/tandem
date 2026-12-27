import Foundation

// Exercise the same binary cache and serial writer as the sidebar without
// an AppKit window, account, network or external CLI.
enum RecentCacheChecks {
  @MainActor private static func checkScopes() {
    let session = Session(id: "demo", title: "并行任务", cwd: "/tmp")
    let chat = Chat(.codex, session, session.cwd)
    let blank = Chat(.codex, nil, "/tmp")
    defer { chat.close(); blank.close() }
    let entry = RecentEntry(session, status: "waitingOnApproval")
    let other = RecentEntry(session, status: "waitingOnUserInput")
    let running = RecentEntry(session, status: "active")
    precondition(SessionScope.waiting.includes(entry, nil, unread: false))
    precondition(SessionScope.waiting.includes(other, chat, unread: false))
    precondition(!SessionScope.waiting.includes(running, chat, unread: true))
    precondition(SessionScope.running.includes(other, nil, unread: false))
    precondition(SessionScope.unread.includes(running, nil, unread: true))
    precondition(!SessionScope.unread.includes(other, chat, unread: false))
    precondition(!SessionScope.drafts.includes(entry, nil, unread: true))
    chat.running = true
    chat.activeTurn = "t"
    precondition(!SessionScope.waiting.includes(entry, chat, unread: false))
    chat.event("item/tool/requestUserInput", ["threadId": "demo", "turnId": "t", "isBlocking": false,
      "questions": [["id": "scope", "question": "还有要求吗？"]]], "ask")
    precondition(SessionScope.waiting.includes(nil, chat, unread: false))
    chat.event("item/commandExecution/requestApproval",
      ["threadId": "demo", "turnId": "t", "command": "swift test"], "approve")
    chat.event("serverRequest/resolved", ["threadId": "demo", "requestId": "ask"], nil)
    precondition(SessionScope.waiting.includes(running, chat, unread: false))
    chat.event("serverRequest/resolved", ["threadId": "demo", "requestId": "approve"], nil)
    precondition(!SessionScope.waiting.includes(entry, chat, unread: false))
    chat.draft = "下一条"
    precondition(SessionScope.drafts.includes(running, chat, unread: false))
    blank.enqueueImageImport { preconditionFailure("cancelled import ran") }
    precondition(SessionScope.drafts.includes(nil, blank, unread: false))
    blank.cancelImageImports()
    precondition(!SessionScope.drafts.includes(nil, blank, unread: false))
    blank.photos = [Attachment(data: Data([1]))]
    precondition(SessionScope.drafts.includes(nil, blank, unread: false))
    blank.photos = []
    precondition(!SessionScope.drafts.includes(nil, blank, unread: false))
    print("PASS pending questions, approvals, stale status, text, image-only drafts and cancelled imports")
  }

  @MainActor private static func checkLoadedMessages() async throws {
    let session = Session(id: UUID().uuidString, title: "仅标题", cwd: "/tmp/仅目录")
    let chat = Chat(.codex, session, session.cwd)
    defer { chat.close() }
    chat.draft = "未发送的草稿"
    let padding = String(repeating: "正文", count: 200)
    let text = padding + "最新问题 🧑🏽‍💻\tCafe\u{301}  范围" + padding
    let items: [JSON] = [
      ["id": "old", "type": "userMessage", "content": [["type": "text", "text": "旧问题 Café"]]],
      ["id": "ask", "type": "agentMessage", "delivery": "async", "text": "选择目标平台",
        "questions": [["title": "目标平台", "options": ["仅选项"]]]],
      ["id": "user", "type": "userMessage", "content": [["type": "text", "text": "目标平台是 macOS"]]],
      // An asynchronous prompt need not have questions or selectable answers.
      ["id": "plain", "type": "agentMessage", "delivery": "async", "text": text],
      ["id": "tool", "type": "commandExecution", "command": "测试命令", "aggregatedOutput": "工具输出 Café"],
      ["id": "example", "type": "agentMessage", "text": "示例 ::browser-complete{title=\"普通引用\"}"],
      ["id": "marker", "type": "agentMessage", "text": "::browser-complete{title=\"界面标记 Café\"}"],
    ]
    precondition(chat.accept(HistoryPage([["id": "turn", "status": "completed", "items": items]])))
    let revision = chat.revision
    let snapshot = LoadedMessages(tab: chat.id, thread: chat.sessionID, title: chat.title,
      cwd: chat.cwd, revision: revision, lines: chat.lines)
    chat.lines = []
    guard let hit = try await snapshot.hit("CAFÉ") else { throw Issue("Missing loaded async message") }
    precondition(hit.id == session.id && hit.title == session.title && hit.cwd == session.cwd)
    precondition(hit.loaded?.tab == chat.id && hit.loaded?.revision == revision && chat.revision != revision)
    precondition(!hit.archived && hit.bodyMatch && hit.snippet.count <= 114)
    precondition(hit.snippet.hasPrefix("…") && hit.snippet.hasSuffix("…"))
    precondition(hit.snippet.range(of: "最新问题 🧑🏽‍💻 Cafe\u{301} 范围", options: .literal) != nil)
    let user = try await snapshot.hit("目标平台")
    let question = try await snapshot.hit("选择目标")
    precondition(user?.snippet == "目标平台是 macOS" && question?.snippet == "选择目标平台")
    let quoted = try await snapshot.hit("  普通引用\n")
    precondition(quoted?.snippet.contains("普通引用") == true)
    for term in ["", " ", "仅标题", "仅目录", "未发送的草稿", "仅选项", "测试命令", "工具输出", "界面标记"] {
      let miss = try await snapshot.hit(term)
      precondition(miss == nil)
    }
    let cancelled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await snapshot.hit("范围")
    }
    do {
      _ = try await cancelled.value
      preconditionFailure("Cancelled loaded search returned a result")
    } catch is CancellationError {}
    print("PASS latest loaded messages, async prompts, bounded Unicode excerpts, hidden content and cancellation")
  }

  @MainActor private static func checkRecentListing() async throws {
    let ids = (0..<54).map { String(format: "019b5e88-5123-751b-8de8-1234567%05d", $0) }
    let deep = ids[52], missing = ids[53]
    var cursors = [String]()
    func read(_ depth: Int, after: String = "", modern: Bool = false) async throws -> RecentListing {
      try await RecentListing.read(loadedPages: depth, revisit: false, after: after, supportsIncludedIDs: modern,
        known: [ids[0], ids[1]], pins: [deep, missing]) { params, _ in
        precondition(params["includedThreadIds"] == nil && params["currentAccountOnly"] as? Bool == true)
        let cursor = params.str("cursor")
        cursors.append(cursor)
        switch cursor {
        case "": return ["data": [["id": ids[0]]], "nextCursor": "A"]
        case "A": return ["data": [["id": ids[1]]], "nextCursor": "B"]
        case "B": return ["data": [["id": deep]], "nextCursor": NSNull()]
        default: preconditionFailure("Unexpected page")
        }
      }
    }
    // A status update on an older CLI must revisit the second page.
    // The third-page pin cannot be declared absent before it is checked.
    let partial = try await read(2)
    precondition(cursors == ["", "A"] && partial.pages == 2 && partial.next == "B")
    precondition(partial.rows.map(\.id) == [ids[0], ids[1]] && partial.absent.isEmpty)
    for modern in [false, true] {
      cursors = []
      let more = try await read(2, after: partial.next, modern: modern)
      precondition(cursors == ["B"] && more.pages == 1 && more.next.isEmpty)
      precondition(more.rows.map(\.id) == [deep] && more.absent.isEmpty)
    }
    cursors = []
    let full = try await read(4)
    precondition(cursors == ["", "A", "B"] && full.pages == 3 && full.next.isEmpty)
    precondition(full.rows.map(\.id) == [ids[0], ids[1], deep] && full.absent == [missing])

    let alias = deep.uppercased(), older = Array(ids[1...51])
    let known = [ids[0]] + older + ["invalid", ids[1]]
    var batches = [[String]]()
    let recent = try await RecentListing.read(loadedPages: 3, revisit: false, after: "", supportsIncludedIDs: true,
      known: known, pins: [alias, missing, alias, ids[0]]) { params, _ in
      precondition(params["cursor"] == nil && params["limit"] as? Int == 50)
      precondition(params["currentAccountOnly"] as? Bool == true && params["archived"] as? Bool == false)
      guard let batch = params["includedThreadIds"] as? [String] else {
        return ["data": [["id": ids[0]]], "nextCursor": "A"]
      }
      batches.append(batch)
      // The CLI echoes a canonical UUID even if the cache used uppercase.
      return ["data": batch.filter { $0 != missing }.map { ["id": $0.lowercased()] }]
    }
    precondition(batches.map(\.count) == [50, 3] && batches.flatMap { $0 } == [alias, missing] + older)
    precondition(recent.pages == 1 && recent.next == "A" && recent.absent == [missing])
    precondition(recent.rows.map(\.id) == [ids[0], deep] + older)

    do {
      _ = try await RecentListing.read(loadedPages: 3, revisit: true, after: "", supportsIncludedIDs: false,
        known: [], pins: []) { params, _ in
        ["data": [JSON](), "nextCursor": params.str("cursor") == "A" ? "B" : "A"]
      }
      preconditionFailure("Repeated listing cursor accepted")
    } catch HistorySearch.Page.Invalid.cursor {}
    for bad: JSON in [
      ["data": [["id": ids[0]]]], ["data": [["id": "!" + deep]]], ["data": [["name": "missing ID"]]],
      ["data": [["id": deep]], "nextCursor": "partial"], ["data": [JSON](), "nextCursor": 42],
    ] {
      do {
        _ = try await RecentListing.read(loadedPages: 1, revisit: true, after: "", supportsIncludedIDs: true,
          known: [], pins: [deep, missing]) { params, _ in
          params["includedThreadIds"] == nil ? ["data": [["id": ids[0]]]] : bad
        }
        preconditionFailure("Invalid targeted reply accepted")
      } catch is HistorySearch.Page.Invalid {}
    }
    print("PASS older CLI page depth, deep pins, targeted batches, manual paging and invalid replies")
  }

  private static func checkArchive() throws {
    var list = ArchiveLibrary()
    let first: JSON = ["id": "a-001", "name": "同名 Café", "cwd": "/alpha", "updatedAt": 100]
    let second: JSON = ["id": "b-002", "name": "同名 Café", "cwd": "/Beta\n目录"]
    try list.append(["data": [first, first, second], "nextCursor": "1"])
    precondition(list.matching(" \n同名 cafe\u{301}  ").map(\.id) == ["a-001", "b-002"])
    precondition(list.matching(" /beTA ").map(\.id) == ["b-002"])
    precondition(list.matching("A-001").map(\.id) == ["a-001"])
    precondition(list.matching("Beta 目录").first?.cwd == "/Beta\n目录")
    precondition(list.matching("Beta\r\n目录").first?.cwd == "/Beta\n目录")
    precondition(list.matching(" \t ").count == 2 && list.matching("gamma").isEmpty)
    try list.append(["data": [JSON](), "nextCursor": "2"])
    let extra: JSON = ["id": "c-003", "title": "Gamma"]
    let invalid: [JSON] = [
      ["data": [extra], "nextCursor": "1"], ["data": [extra], "nextCursor": 3],
      ["data": [extra, ["name": "无编号"]]], ["data": Array(repeating: extra, count: 51)],
    ]
    for reply in invalid {
      do {
        try list.append(reply)
        preconditionFailure("Invalid archive page accepted")
      } catch let e as Issue {
        precondition(e.message.contains("归档列表"))
      }
      precondition(list.cursor == "2" && list.rows.count == 2)
    }
    let old = list.rows[0]
    list.restored(old.id)
    try list.append(["data": [first, extra, second]])
    precondition(list.rows.map(\.id) == ["b-002", "c-003"] && list.cursor.isEmpty)
    precondition(list.matching("gamma").map(\.id) == ["c-003"])

    let latest: JSON = ["id": old.id, "name": "外部改名", "cwd": "/new", "updatedAt": 200]
    let updated = try ArchiveLibrary.restoredSession(["thread": latest], previous: old)
    precondition(updated.id == old.id && updated.title == "外部改名" && updated.cwd == "/new")
    precondition(updated.updated == Date(timeIntervalSince1970: 200))
    for invalidPath in ["", "relative", "/project\0invalid"] {
      let partial: JSON = ["id": old.id, "preview": "首条提问", "cwd": invalidPath]
      let kept = try ArchiveLibrary.restoredSession(["thread": partial], previous: old)
      precondition(kept.title == old.title && kept.cwd == old.cwd && kept.updated == old.updated)
    }
    for response: JSON in [[:], ["thread": second]] {
      do {
        _ = try ArchiveLibrary.restoredSession(response, previous: old)
        preconditionFailure("Unrelated restore accepted")
      } catch is Issue {}
    }
    print("PASS archive title/path/ID filters, retry, duplicate pages and authoritative restore metadata")
  }

  @MainActor static func run(in root: URL) async throws {
    try checkArchive()
    try await checkRecentListing()
    checkScopes()
    try await checkLoadedMessages()
    let id = "019b5e88-5123-751b-8de8-123456780001"
    let compact = id.replacingOccurrences(of: "-", with: "")
    let good = [id, id.uppercased(), compact, "urn:uuid:" + id, "{\(id)}"]
    let bad = ["", "bad-cache-id", " " + id, id + "\u{0}", "{" + compact + "}",
      "urn:uuid:" + compact, "URN:UUID:" + id, String(repeating: "Ｇ", count: 10) + "ab",
      "!" + compact.dropLast(), id.dropFirst() + "g"]
    precondition((bad + good).filter(RecentEntry.canRequest) == good)
    print("PASS malformed local IDs cannot invalidate a batch of pinned or older threads")

    let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let fm = FileManager.default
    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: folder) }
    let file = folder.appendingPathComponent("recent.plist")
    let a = RecentEntry(Session(id: "a", title: "é", cwd: "/project/é"))
    let b = RecentEntry(Session(id: "b", title: "e\u{301}", cwd: "/project/e\u{301}",
      updated: Date(timeIntervalSince1970: 1234.125)))
    let owner = RecentCache.Writer(), peer = RecentCache.Writer()
    @discardableResult func save(_ writer: RecentCache.Writer, _ rows: [RecentEntry],
      _ pins: [String], editing: String? = nil, excluding: Set<String> = []) throws -> RecentCache {
      try RecentCache.Writer.queue.sync {
        try writer.save(RecentCache(rows: rows, pins: pins), to: file, editing: editing, excluding: excluding)
      }
    }
    // An offline peer only has the first page. Keep the pin and its
    // metadata even after repeated partial refreshes.
    try save(owner, [a, b], [b.id], editing: b.id)
    for _ in 0..<3 { try save(peer, [a], []) }
    let recovered = try RecentCache.read(file)
    precondition(recovered == RecentCache(rows: [a, b], pins: [b.id]))
    let attrs = try fm.attributesOfItem(atPath: file.path)
    precondition((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    let confirmed = try save(peer, [a], [b.id], excluding: [b.id])
    precondition(confirmed.rows == [a])
    print("PASS exact offline metadata, partial pages, peer pin and confirmed omission")

    // Make a real write fail, then retry with no further local edits.
    let hold = folder.appendingPathComponent("aside")
    try fm.moveItem(at: file, to: hold)
    try fm.createDirectory(at: file, withIntermediateDirectories: false)
    do {
      try save(peer, [a], [a.id], editing: a.id)
      preconditionFailure("replaced a directory")
    } catch CocoaError.fileReadUnknown {}
    try fm.removeItem(at: file)
    try fm.moveItem(at: hold, to: file)
    let retry = try save(peer, [a], [a.id])
    precondition(retry.pins == [a.id, b.id])
    try save(owner, [a], [b.id], editing: a.id)
    let later = try save(peer, [a], retry.pins)
    precondition(later.pins == [b.id])
    print("PASS failed pin update retries without replaying it over a later removal")

    let damaged = Data("not a plist".utf8)
    try damaged.write(to: file)
    do {
      try save(peer, [a], [])
      preconditionFailure("overwrote a damaged cache on idle refresh")
    } catch CocoaError.propertyListReadCorrupt {}
    let untouched = try Data(contentsOf: file)
    precondition(untouched == damaged)
    try save(peer, [a], [a.id], editing: a.id)
    let backups = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
      .filter { $0.lastPathComponent.hasPrefix("recent.recovery-") }
    guard backups.count == 1, try Data(contentsOf: backups[0]) == damaged,
      try RecentCache.read(file)?.pins == [a.id] else { throw Issue("Lost the original cache or new pin") }
    print("PASS idle refresh preserves a corrupt index and an explicit edit keeps one recovery copy")
  }
}
