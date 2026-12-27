#if os(Linux)
// Only the window, view notifications and quota sidebar are absent from the
// Linux harness. Chat, history, the fallback clock and the CLI pipe are real.
@propertyWrapper struct Published<Value> { var wrappedValue: Value }
protocol ObservableObject: AnyObject {}
struct ChangeNotification { func send() {} }
extension ObservableObject { var objectWillChange: ChangeNotification { .init() } }

final class NSView {}
final class ReadingStore {}
@MainActor final class Model {
  let workspaceSuspended = false
  func scheduleSave() {}
}
@MainActor final class Meter {
  let account = 0
  func receive(_ method: String, _ params: JSON) {}
}
#endif
