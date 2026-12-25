import SwiftUI
@main struct ProjectModeTests {
  @MainActor static func main() throws {
    let args = CommandLine.arguments
    let prefs = UserDefaults(suiteName: args[1])!
    let a = Chat(.codex,nil,args[2])
    let b = Chat(.codex,nil,args[2]+"/.")
    let other = Chat(.codex,nil,args[3])
    if args[4] == "set" {
      ProjectMode.restore(a,defaults:prefs)
      precondition(a.mode == .readOnly)
      prefs.set(true,forKey:ProjectMode.key(a.cwd)!)
      ProjectMode.restore(a,defaults:prefs)
      precondition(a.mode == .workspace)
      ProjectMode.choose(.workspace,for:a,defaults:prefs)
      a.select("test")
      ProjectMode.restore(b,defaults:prefs)
      precondition(a.mode == .workspace && b.sandbox=="workspace-write")
      ProjectMode.choose(.fullAccess,for:b,defaults:prefs)
      ProjectMode.restore(a,defaults:prefs)
      let thread=a.mode.threadParameters(a.cwd)
      let turn=a.mode.turnParameters(a.cwd)
      precondition(thread.str("sandbox") == "danger-full-access")
      precondition(turn.obj("sandboxPolicy").str("type") == "dangerFullAccess")
      precondition(thread.str("approvalPolicy") == "never" && turn.str("approvalPolicy") == "never")
      ProjectMode.restore(other,defaults:prefs)
      precondition(other.mode == .readOnly)
      precondition(prefs.synchronize())
    } else {
      ProjectMode.restore(a,defaults:prefs)
      precondition(a.mode == .fullAccess)
      ProjectMode.choose(.readOnly,for:b,defaults:prefs)
      ProjectMode.restore(a,defaults:prefs)
      precondition(a.sandbox=="read-only")
      precondition(a.mode.turnParameters(a.cwd).str("approvalPolicy")=="on-request")
      prefs.removePersistentDomain(forName:args[1])
    }
    print("PASS",args[4])
  }
}
