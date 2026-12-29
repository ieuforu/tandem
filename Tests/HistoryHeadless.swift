#if os(Linux)
// Share the production Chat, history and fallback clock on Linux. The
// history suite links the CLI pipe and SendPathTest supplies its own RPC.
@propertyWrapper struct Published<Value> { var wrappedValue: Value }
protocol ObservableObject: AnyObject {}
struct ChangeNotification { func send() {} }
extension ObservableObject { var objectWillChange: ChangeNotification { .init() } }

final class NSView {}
final class ReadingStore {}
@MainActor final class Model {
  weak var chat: Chat? {
    willSet { if newValue !== chat { newValue?.revealText() } }
  }
  let backgroundDeltas = BackgroundDeltas()
  var workspaceIsFront = false
  let workspaceSuspended = false
  func scheduleSave() {}
}
@MainActor final class Meter {
  let account = 0
  func receive(_ method: String, _ params: JSON) {}
}
#endif
