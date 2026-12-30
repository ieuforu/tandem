import SwiftUI

// Only standalone Codex markers in an assistant's prose reach this view.
// Resolve the source before reading anything, never from a web view request.
struct ReplyWidget: Hashable, Sendable {
  static let prefix = "\u{e200}visualize\u{e202}"
  private struct Payload: Decodable {
    var path: String
    var title: String?
    var mode: String?
  }
  let path: String
  let title: String
  let wide: Bool
  let automatic: Bool

  init?(_ line: String, session: String, project: String) {
    guard !session.isEmpty, line.hasPrefix(Self.prefix), line.hasSuffix("\u{e201}"),
      line.utf8.count < 8192,
      let data = try? JSONDecoder().decode(Payload.self, from: Data(line.utf8.dropFirst(Self.prefix.utf8.count).dropLast(3))),
      data.path.hasPrefix("/"), data.path.hasSuffix(".html"), data.path.utf8.count < Int(PATH_MAX),
      !data.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    else { return nil }
    let home = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap {
      $0.isEmpty ? nil : $0
    } ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
    func relative(_ base: String) -> [String]? {
      let root = base.hasSuffix("/") ? base : base + "/"
      guard root != "/", data.path.utf8.starts(with: root.utf8) else { return nil }
      let names = data.path.utf8.dropFirst(root.utf8.count).split(separator: 47, omittingEmptySubsequences: false)
      guard names.count <= 16, names.allSatisfy({ !$0.isEmpty && $0.first != 46 }) else { return nil }
      return names.map { String(decoding: $0, as: UTF8.self) }
    }
    if let parts = relative(home) {
      guard parts.count == 6, parts[0] == "visualizations", parts[4].utf8.elementsEqual(session.utf8),
        zip(parts[1...3], [4, 2, 2]).allSatisfy({ name, count in
          name.utf8.count == count && name.utf8.allSatisfy { (48...57).contains($0) }
        }) else { return nil }
      automatic = true
    } else {
      guard let parts = relative(project), parts.count >= 2 else { return nil }
      // The default session starts in ~. Codex may place task-specific
      // output below Documents/Codex instead of a top-level work folder.
      let task = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/Codex")
      let inTask = relative(task.path)?.dropLast().contains(where: { $0 == "work" || $0 == "outputs" }) == true
      guard parts[0] == "work" || parts[0] == "outputs" || inTask else { return nil }
      automatic = false
    }
    path = data.path
    wide = data.mode == "wide"
    let label = data.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    title = label.isEmpty ? "交互预览" : String(label.prefix(100))
  }
}

struct ReplyWidgetView: View {
  let source: ReplyWidget
  let autoload: Bool
  @State private var fragment: String?
  @State private var failed = false
  @State private var height: CGFloat = 0
  @State private var wide = false
  @State private var attempt = 0

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 7) {
        Image(systemName: "rectangle.and.hand.point.up.left").accessibilityHidden(true)
        Text(verbatim: source.title).lineLimit(1)
        Spacer(minLength: 4)
        if failed {
          Text("无法加载").foregroundStyle(.secondary)
          Button("重试") { failed = false; height = 0; attempt += 1 }
        } else if !autoload && attempt == 0 {
          Button("打开离线预览") { attempt += 1 }.help(source.path)
        } else if height == 0 {
          ProgressView().controlSize(.small)
        } else if source.wide {
          Button(wide ? "适应宽度" : "展开宽版") { wide.toggle() }
        }
      }
      .buttonStyle(.link).font(.system(size: 12)).foregroundStyle(.secondary)
      if let fragment, !failed {
        let page = WidgetWeb(fragment: fragment, onHeight: { height = $0 }, onFailure: {
          failed = true
          self.fragment = nil
        }).frame(height: max(height, 44)).id(attempt)
        if source.wide {
          GeometryReader { proxy in
            ScrollView(.horizontal) {
              page.frame(width: wide ? max(1024, proxy.size.width) : proxy.size.width)
            }
          }.frame(height: max(height, 44))
        } else {
          page.frame(maxWidth: .infinity)
        }
      }
    }
    .task(id: attempt) {
      guard autoload || attempt > 0, fragment == nil, !failed else { return }
      let task = Task.detached(priority: .userInitiated) { [source] in
        try ProjectReader.widget(at: source.path)
      }
      let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
      guard !Task.isCancelled else { return }
      switch result {
      case .success(let html): fragment = WidgetStyle.prefix + html
      case .failure: failed = true
      }
    }
  }
}
