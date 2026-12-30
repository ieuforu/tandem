import SwiftUI
#if LIVE
  @testable import TandemCore
#endif

@main struct ProjectModeTests {
  @MainActor static func main() throws {
    let args = CommandLine.arguments
    let prefs = UserDefaults(suiteName: args[1])!
    let a = Chat(.codex, nil, args[2])
    let b = Chat(.codex, nil, args[2] + "/.")
    let other = Chat(.codex, nil, args[3])
    let key = ProjectMode.key(a.cwd)!
    func restore(_ chat: Chat) { ProjectMode.restore(chat, defaults: prefs) }
    func choose(_ value: CodexMode, _ chat: Chat, remember: Bool = false) {
      precondition(ProjectMode.choose(value, for: chat, target: ProjectMode.Target(chat)!,
        remember: remember, defaults: prefs))
    }

    if args[4] == "set" {
      restore(a)
      precondition(a.mode == .readOnly)
      prefs.set(true, forKey: key)
      restore(a)
      precondition(a.mode == .workspace)
      choose(.workspace, a, remember: true)
      a.select("test")
      restore(b)
      precondition(a.mode == .workspace && b.sandbox == "workspace-write")

      let cancelled = AccessRequest(ProjectMode.Target(b)!)
      cancelled.select(.fullAccess, for: b, defaults: prefs)
      cancelled.remember = true
      precondition(b.mode == .workspace && cancelled.pending == .fullAccess)
      let onlyHere = AccessRequest(ProjectMode.Target(b)!)
      onlyHere.select(.fullAccess, for: b, defaults: prefs)
      precondition(!onlyHere.remember && onlyHere.pending == .fullAccess)
      onlyHere.confirm(for: b, defaults: prefs)
      restore(a)
      restore(b)
      precondition(a.mode == .workspace && b.mode == .fullAccess)
      precondition(ProjectMode.saved(key, session: "", defaults: prefs) == .workspace)
      b.sessionID = "first"
      precondition(ProjectMode.saved(key, session: "first", defaults: prefs) == .fullAccess)
      let thread = b.mode.threadParameters(b.cwd)
      let turn = b.mode.turnParameters(b.cwd)
      precondition(thread.str("sandbox") == "danger-full-access")
      precondition(turn.obj("sandboxPolicy").str("type") == "dangerFullAccess")
      precondition(thread.str("approvalPolicy") == "never" && turn.str("approvalPolicy") == "never")
      for mode in [CodexMode.readOnly, .workspace] {
        precondition(mode.threadParameters(b.cwd).str("approvalPolicy") == "on-request")
        precondition(mode.turnParameters(b.cwd).str("approvalPolicy") == "on-request")
      }
      print("PASS session-only first send and queued-message lookup")

      let lower = AccessRequest(ProjectMode.Target(b)!)
      lower.select(.workspace, for: b, defaults: prefs)
      precondition(b.mode == .workspace && lower.pending == nil)
      let directory = AccessRequest(ProjectMode.Target(b)!)
      directory.select(.fullAccess, for: b, defaults: prefs)
      directory.remember = true
      directory.confirm(for: b, defaults: prefs)
      restore(a)
      precondition(a.mode == .workspace)
      choose(.readOnly, a)
      a.sessionID = "second"
      precondition(ProjectMode.saved(key, session: "second", defaults: prefs) == .readOnly)
      precondition(ProjectMode.saved(key, session: "fresh", defaults: prefs) == .fullAccess)
      restore(other)
      precondition(other.mode == .readOnly)
      print("PASS explicit directory default, draft downgrade and different directory")

      let old = ProjectMode.Target(other)!
      let stale = AccessRequest(old)
      stale.select(.workspace, for: other, defaults: prefs)
      stale.remember = true
      func reject(_ chat: Chat) {
        precondition(!ProjectMode.choose(.fullAccess, for: chat, target: old,
          remember: true, defaults: prefs))
      }
      reject(a)
      other.running = true
      stale.confirm(for: other, defaults: prefs)
      precondition(other.mode == .readOnly && prefs.object(forKey: old.project) == nil)
      reject(other)
      other.running = false
      other.archiving = true
      reject(other)
      other.archiving = false
      other.sessionID = "new"
      reject(other)
      precondition(other.mode == .readOnly && prefs.object(forKey: old.project) == nil)

      let draft = Chat(.codex, nil, args[2])
      choose(.fullAccess, draft)
      draft.invalidateLogin()
      restore(draft)
      precondition(draft.mode == .readOnly && ProjectMode.Target(draft) == nil)
      draft.confirmLogin()
      restore(draft)
      precondition(draft.mode == .readOnly)
      draft.sessionID = "after-login"
      precondition(ProjectMode.saved(key, session: "after-login", defaults: prefs) == .readOnly)
      let manager = FileManager.default
      let replacement = args[3] + "/replacement"
      try manager.createDirectory(atPath: replacement, withIntermediateDirectories: false)
      let swapped = Chat(.codex, nil, replacement)
      let before = ProjectMode.Target(swapped)!
      try manager.moveItem(atPath: replacement, toPath: replacement + "-old")
      try manager.createDirectory(atPath: replacement, withIntermediateDirectories: false)
      precondition(!ProjectMode.choose(.fullAccess, for: swapped, target: before, remember: true, defaults: prefs))
      precondition(swapped.mode == .readOnly)
      print("PASS stale permission actions rejected across turn, tab, login, archive and directory changes")
      precondition(prefs.synchronize())
    } else {
      defer { prefs.removePersistentDomain(forName: args[1]) }
      restore(a)
      precondition(a.mode == .fullAccess)
      b.sessionID = "second"
      restore(b)
      precondition(b.mode == .readOnly)
      choose(.readOnly, a, remember: true)
      b.sessionID = "first"
      restore(b)
      precondition(b.mode == .fullAccess)
      let fresh = Chat(.codex, nil, args[2])
      restore(fresh)
      precondition(fresh.sandbox == "read-only")
      precondition(fresh.mode.turnParameters(a.cwd).str("approvalPolicy") == "on-request")
      print("PASS remembered scopes and directory reset across processes")
    }
  }
}
