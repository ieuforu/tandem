import SwiftUI
#if LIVE
  @testable import TandemCore
#endif

@MainActor enum ReviewCommentChecks {
  static func run() async throws {
    let root = FileManager.default.temporaryDirectory.path
    let model = Model()
    let chat = Chat(.codex, nil, root), other = Chat(.codex, nil, root)
    defer { chat.close(); other.close() }
    chat.workspace = model
    chat.meter = model.meter
    other.workspace = model
    model.chat = chat
    chat.sessionID = "fixture-é"
    other.sessionID = chat.sessionID
    let original = "已有草稿 👩🏽‍💻 e\u{301}\n"
    let photo = Attachment(data: Data([1, 2, 3]))
    chat.draft = original
    chat.photos = [photo]
    let patch = try TurnPatch("""
      diff --git a/A.swift b/A.swift
      --- a/A.swift
      +++ b/A.swift
      @@ -4 +4 @@
      -  let inset = 12
      +  let inset = 16
      diff --git a/B.swift b/B.swift
      --- a/B.swift
      +++ b/B.swift
      @@ -8 +8 @@
      -  return "旧"
      +  return "新"
      """)
    guard let a = patch.lines.reviewTarget(at: 5), let b = patch.lines.reviewTarget(at: 10),
      let removed = patch.lines.reviewTarget(at: 4) else { throw Issue("missing comment targets") }

    // No review view survives this scope. An unmounted chat, a hidden
    // inspector and an empty live replacement all need the same recovery.
    let left = a.inTurn(Data("turn-é".utf8)), right = a.inTurn(Data("turn-e\u{301}".utf8))
    do {
      let pane = ReviewComments.forChat(chat)
      pane.begin(left)
      pane.save("第一轮")
      pane.begin(right)
      pane.save("第二轮")
      pane.begin(b)
      pane.edit?.text = "还在编辑\n请保留"
      chat.turnDiff.begin("turn")
      chat.turnDiff.replace(patch.lines.source, for: "turn")
      chat.turnDiff.replace("", for: "turn")
    }
    model.chat = other
    guard !ReviewComments.forChat(other).hasWork else { throw Issue("another tab inherited notes") }
    model.chat = chat
    let restored = ReviewComments.forChat(chat)
    guard restored.hasWork, restored.notes.count == 2, restored[left] == "第一轮", restored[right] == "第二轮",
      let originalEdit = restored.edit, originalEdit.target == b, originalEdit.text == "还在编辑\n请保留"
    else { throw Issue("reopening a review lost or merged pending work") }
    restored.cancel()
    restored.begin(left)
    originalEdit.text = "迟到的输入"
    guard restored.edit?.text == "第一轮" else { throw Issue("a detached field changed a new edit") }
    restored.cancel()
    chat.sessionID = "fixture-e\u{301}"
    guard !ReviewComments.forChat(chat).hasWork else { throw Issue("changed session reused notes") }
    chat.sessionID = other.sessionID
    guard !restored.addToDraft(in: chat), !ReviewComments.forChat(chat).hasWork else {
      throw Issue("an expired review survived a context replacement")
    }
    weak var released: Chat?
    do {
      let transient = Chat(.codex, nil, root)
      released = transient
      ReviewComments.forChat(transient).begin(a)
      transient.close()
    }
    guard released == nil else { throw Issue("a cached review retained a closed chat") }
    print("PASS remounted review, empty live update, unfinished text, distinct turns and weak chat ownership")

    let comments = ReviewComments(chat)
    let change: JSON = ["kind": ["type": "add"], "path": "Pad.swift", "diff": "let padding = 16"]
    let event: JSON = ["type": "fileChange", "id": "apply_patch", "status": "completed", "changes": [change]]
    guard let firstEdit = Chat.line(event, turn: "turn-one"), let nextEdit = Chat.line(event, turn: "turn-two")
    else { throw Issue("missing synthetic history edits") }
    let history = try FileChangeHistory([firstEdit, firstEdit, nextEdit])
    for entry in history.turns.flatMap(\.events) {
      let lines = try DiffLines(entry.row.text, review: .history(entry.row, id: entry.id))
      guard let target = lines.reviewTarget(at: 1) else { throw Issue("missing literal history line") }
      comments.begin(target)
      comments.save("记录 \(comments.notes.count)")
    }
    guard comments.notes.count == 3, Set(comments.notes.map(\.id)).count == 3 else {
      throw Issue("history edits with a repeated ID or display suffix shared a comment")
    }
    comments.discard()
    comments.begin(a)
    comments.save(" \t\n")
    guard comments.notes.isEmpty, comments.editing == a else { throw Issue("accepted a blank comment") }
    comments.save("调整间距")
    comments.begin(removed)
    comments.save("要删除的批注")
    comments.begin(b)
    comments.save("保留旧值\n这里有测试依赖。")
    comments.begin(removed)
    comments.remove()
    comments.begin(a)
    comments.cancel()
    guard comments[a] == "调整间距", comments[removed] == nil,
      comments.notes.map(\.id) == [a, b], chat.draft.utf8.elementsEqual(original.utf8)
    else { throw Issue("editing, deleting or cancelling changed another note or the draft") }
    comments.begin(a)
    guard !comments.addToDraft(in: chat) else { throw Issue("inserted during an unfinished edit") }
    comments.save("这里保持 12，16 太宽了")
    model.chat = other
    guard !comments.addToDraft(in: other), !comments.addToDraft(in: chat) else {
      throw Issue("a different tab received the notes")
    }
    model.chat = chat
    chat.sessionID = "fixture-e\u{301}"
    guard !comments.addToDraft(in: chat) else { throw Issue("accepted a different thread") }
    chat.sessionID = other.sessionID
    guard comments.notes.count == 2, chat.draft.utf8.elementsEqual(original.utf8), other.draft.isEmpty
    else { throw Issue("a stale action modified a draft or lost the notes") }

    // A later edit to the original draft must survive the single insertion.
    chat.draft += "继续"
    guard comments.addToDraft(in: chat), comments.notes.isEmpty, !comments.addToDraft(in: chat),
      chat.draft.utf8.starts(with: (original + "继续\n\n").utf8),
      let first = chat.draft.range(of: "A.swift:4"),
      let second = chat.draft.range(of: "B.swift:8"), first.upperBound < second.lowerBound,
      chat.draft[first.upperBound..<second.lowerBound].contains("+  let inset = 16\n这里保持 12，16 太宽了"),
      chat.draft[second.upperBound...].contains("-  return \"旧\"\n保留旧值\n这里有测试依赖。"),
      !chat.draft.contains("要删除的批注"), !chat.draft.contains("调整间距"),
      chat.photos.map(\.id) == [photo.id], !chat.running, chat.lines.isEmpty, other.draft.isEmpty
    else { throw Issue("draft insertion lost context, changed attachments or submitted the draft") }

    let after = chat.draft
    comments.begin(a)
    comments.save("不写入")
    comments.discard()
    guard !comments.addToDraft(in: chat), comments.notes.isEmpty, comments.editing == nil else {
      throw Issue("discarded notes were inserted")
    }
    comments.begin(b)
    comments.save("登录已变更")
    ReviewComments.forChat(chat).begin(a)
    model.meter.invalidateAccount()
    guard !comments.addToDraft(in: chat), chat.draft == after, comments.notes.count == 1,
      !ReviewComments.forChat(chat).hasWork else {
      throw Issue("a stale account could update the draft")
    }
    chat.confirmLogin()
    guard !comments.addToDraft(in: chat), chat.draft == after else {
      throw Issue("confirming another login adopted pending comments")
    }
    print("PASS review comments across files, edit/cancel/delete, single draft append, attachments and tab/account isolation")
  }
}
