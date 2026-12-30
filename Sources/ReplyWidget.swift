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

struct StreamingWidget: View {
  @Environment(\.feedPriority) private var priority
  let slot: WidgetWeb.Slot

  var body: some View {
    Text("正在准备交互预览…").font(.callout).foregroundStyle(.secondary)
      .task(id: slot) {
        do { try await priority?.waitForIdle() } catch { return }
        if !Task.isCancelled { WidgetWeb.prewarm(slot) }
      }
  }
}

struct ReplyWidgetView: View {
  @Environment(\.feedPriority) private var priority
  let source: ReplyWidget
  let identity: WidgetWeb.Identity
  let columnWidth: CGFloat?
  // Existing session HTML can auto-open only in the first slot. Every
  // GenUI card can load its data without granting permission for HTML.
  let autoload: Bool
  private enum Access { case checking, manual, opened }
  @State private var access = Access.checking
  private var motion = InterfaceMotion()
  @State private var document: WidgetWeb.Document?
  @State private var measuredWidth: CGFloat = 0
  private var width: CGFloat { columnWidth ?? measuredWidth }
  @State private var failed = false
  @State private var height: CGFloat = 0
  @State private var presented: CGFloat = 0
  @State private var wide = false
  @State private var attempt = 0

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      // GenUI has its own title, hint and reset button.
      if failed || access == .manual || (document != nil && (source.wide || document?.isGenUI != true)) {
        HStack(spacing: 7) {
          Image(systemName: "rectangle.and.hand.point.up.left").accessibilityHidden(true)
          Text(verbatim: source.title).lineLimit(1)
          Spacer(minLength: 4)
          if failed {
            Text("无法加载").foregroundStyle(.secondary)
            Button("重试") { failed = false; height = 0; presented = 0; attempt += 1 }
          } else if access == .manual {
            Button("打开离线预览") { access = .opened; attempt += 1 }.help(source.path)
          } else if height == 0 {
            ProgressView().controlSize(.small).accessibilityLabel("正在加载交互预览")
          } else if source.wide {
            Button(wide ? "适应宽度" : "展开宽版") { wide.toggle() }
          }
        }
        .buttonStyle(.link).font(.system(size: 12)).foregroundStyle(.secondary)
      }
      if !failed && access != .manual {
        let pageWidth = wide ? max(1024, width) : width
        let legacy = document?.isGenUI == false
        let initial = WidgetWeb.reservedHeight(identity, width: pageWidth) ?? (legacy ? 104 : 20)
        let reserved = presented > 0 ? presented : initial
        Color.clear.frame(height: reserved)
          .overlay(alignment: .topLeading) {
            if let document {
              let page = WidgetWeb(identity: identity, source: document, width: pageWidth,
                initialHeight: reserved, reduceMotion: motion.reduced, onHeight: { value, visible in
                if height != value { height = value }
                if presented != visible { presented = visible }
              }, onFailure: { warmStart in
                self.document = nil
                // A lost speculative process gets one ordinary cold mount.
                if warmStart && attempt == 0 { attempt += 1 }
                else { failed = true }
              }).frame(height: max(44, height > 0 ? height : initial)).id(attempt)
                .transaction { $0.animation = nil }
              Group {
                if source.wide {
                  GeometryReader { proxy in
                    ScrollView(.horizontal) {
                      page.frame(width: wide ? max(1024, proxy.size.width) : proxy.size.width)
                    }
                  }.frame(height: reserved)
                } else {
                  page.frame(maxWidth: .infinity)
                }
              }
              .opacity(height == 0 ? 0 : 1)
              .allowsHitTesting(height > 0)
              .accessibilityHidden(height == 0)
              .animation(motion.content, value: height > 0)
            }
          }
          .background(alignment: .topLeading) {
            if height == 0 && reserved == 20 {
              Text("正在准备交互预览…").font(.callout).foregroundStyle(.secondary)
            } else if height == 0 && legacy {
              RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.secondary.opacity(0.06)).accessibilityHidden(true)
            }
          }
          .clipped()
      }
    }
    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { if columnWidth == nil { measuredWidth = $0 } }
    .task(id: width > 0 ? attempt : nil) {
      guard width > 0, access != .manual, document == nil, !failed else { return }
      // Skip WebKit creation for rows that are just flying past.
      if attempt == 0 && !WidgetWeb.hasPage(identity) && !WidgetWeb.hasWarmPage(identity) {
        do { try await Task.sleep(for: .milliseconds(65)) } catch { return }
      }
      if attempt == 0 {
        do { try await priority?.waitForIdle() } catch { return }
      }
      let prefix = autoload || access == .opened ? nil : WidgetWeb.genUIMarker
      let task = Task.detached(priority: .userInitiated) { [source] in
        try ProjectReader.widget(at: source.path, requiringPrefix: prefix).map(WidgetWeb.Document.init)
      }
      let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
      // A fling may have begun during the file read. Keep the cached
      // height in the meantime; assigning the document mounts WebKit.
      if attempt == 0 {
        do { try await priority?.waitForIdle() } catch { return }
      }
      guard !Task.isCancelled else { return }
      switch result {
      case .success(nil):
        WidgetWeb.discard(identity)
        access = .manual
      case .success(let checked?):
        WidgetWeb.validateHeight(identity, source: checked)
        document = checked
      case .failure:
        WidgetWeb.discard(identity)
        failed = true
      }
    }
  }
}
