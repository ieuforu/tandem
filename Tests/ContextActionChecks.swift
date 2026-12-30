import Combine
import Foundation
#if LIVE
  @testable import TandemCore
#endif

@MainActor struct ContextActionChecks {
  static func run() async throws {
    let root = FileManager.default.temporaryDirectory.path
    let model = Model()
    defer { model.pendingSave?.cancel() }
    let blocked = ["detached", "offline", "unknown", "pending", "photo", "account", "running"]
    let stale = ["busy", "phone", "readTimeout", "wrongThread", "switched", "edit", "logout", "disconnected"]
    let start = ["rejected", "timeout", "editDuringStart", "duplicate", "empty", "success"]
    for mode in blocked + stale + start {
      let chat = Chat(.codex, Session(id: "demo", title: "fixture", cwd: root), root)
      let rpc = chat.rpc
      defer { rpc.read = nil; chat.close() }
      chat.workspace = model
      model.chat = chat
      chat.meter = model.meter
      rpc.shared = true
      chat.attached = mode != "detached"
      rpc.connected = mode != "offline"
      chat.ready = true
      chat.lastStatus = mode == "unknown" ? "unknown" : "completed"
      chat.contextUsed = 1
      chat.contextMax = 1_000
      let draft = mode == "empty" ? "" : mode == "duplicate" ? "/compact" : "  草稿 👩🏽‍💻 e\u{301}\n"
      let edited = "  草稿 👩🏽‍💻 é\n"
      chat.draft = draft
      if mode == "pending" { chat.requests = [Consent(key: "q", title: "审批", detail: "", yes: [:], no: [:])] }
      if mode == "photo" { chat.photos = [Attachment(data: Data([1]))] }
      if mode == "account" { chat.invalidateLogin() }
      if mode == "running" { chat.running = true }

      // Catch even a transient clear/restore, which would discard editor selection.
      var edits = 0
      let observer = chat.$draft.dropFirst().sink { _ in edits += 1 }
      defer { observer.cancel() }
      var calls = [String]()
      rpc.read = { method, params in
        precondition(params.count == 1 && params.str("threadId") == "demo", mode)
        precondition(chat.draft.utf8.elementsEqual(draft.utf8), mode)
        calls.append(method)
        if method == "thread/read" {
          precondition(calls.count == 1, mode)
          switch mode {
          case "phone": rpc.emit("turn/started", ["turn": ["id": "t", "status": "inProgress"]])
          case "readTimeout": throw RPCTimeout(method: method)
          case "switched": model.chat = nil
          case "edit": chat.draft = edited
          case "logout": chat.invalidateLogin()
          case "disconnected": rpc.connected = false
          case "duplicate":
            let panel = await ContextCompaction.fromPanel(chat)
            let slash = await ContextCompaction.manual(chat, draft: draft)
            precondition(panel != nil && slash != nil)
          default: break
          }
          let id = mode == "wrongThread" ? "other" : "demo"
          return ["thread": ["id": id, "status": ["type": mode == "busy" ? "active" : "idle"]] as JSON]
        }
        precondition(method == "thread/compact/start" && chat.running && chat.automaticCompaction, mode)
        if mode == "timeout" { throw RPCTimeout(method: method) }
        if mode == "editDuringStart" { chat.draft = edited }
        if mode == "rejected" || mode == "editDuringStart" { throw Issue("unsupported") }
        rpc.emit("turn/started", ["turn": ["id": "t", "status": "inProgress"]])
        return [:]
      }

      precondition((ContextCompaction.manualBlock(chat) != nil) == blocked.contains(mode), mode)
      let reason = await ContextCompaction.fromPanel(chat)
      let success = ["duplicate", "empty", "success"].contains(mode)
      precondition((reason == nil) == success, mode)
      if success || mode == "phone" {
        precondition(chat.running && chat.automaticCompaction == success, mode)
        rpc.emit("turn/completed", ["turn": ["id": "t", "status": "completed"]])
      }
      let changed = mode == "edit" || mode == "editDuringStart"
      let expected = blocked.contains(mode) ? [] : stale.contains(mode) ? ["thread/read"]
        : ["thread/read", "thread/compact/start"]
      precondition(calls == expected && rpc.submitted.isEmpty && chat.pendingUser == nil, mode)
      precondition(chat.draft.utf8.elementsEqual((changed ? edited : draft).utf8) && edits == (changed ? 1 : 0), mode)
      precondition(chat.running == (mode == "running") && !chat.automaticCompaction, mode)
      precondition(chat.lastStatus == (mode == "unknown" ? "unknown" : "completed"), mode)
    }
    print("PASS context panel draft preservation, idle and account checks, concurrent requests and start failures")
  }
}
