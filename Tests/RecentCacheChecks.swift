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

  @MainActor static func run(in root: URL) async throws {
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
