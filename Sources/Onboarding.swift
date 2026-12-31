import SwiftUI
#if LIVE
  @testable import TandemCore
#endif

@MainActor enum FirstRun {
  static let finished = "Tandem.onboarding.finished"
  static let folder = "Tandem.newChatDirectory"
  static let show = Notification.Name("Tandem.showOnboarding")

  static func shouldPresent(storage: URL, defaults: UserDefaults = .standard) -> Bool {
    guard !defaults.bool(forKey: finished) else { return false }
    // Workspaces predate onboarding. Don't interrupt an existing installation.
    if FileManager.default.fileExists(atPath: storage.path) {
      defaults.set(true, forKey: finished)
      return false
    }
    return true
  }

  static func directory(_ defaults: UserDefaults = .standard) -> String {
    guard let path = defaults.string(forKey: folder), path.hasPrefix("/"), !path.utf8.contains(0)
    else { return NSHomeDirectory() }
    return path
  }

  static func label(_ path: String) -> String {
    path == NSHomeDirectory() ? "主目录（~）" : (path as NSString).abbreviatingWithTildeInPath
  }

  @MainActor struct Project {
    let path: String
    let key: String?
    let original: CodexMode
    var mode: CodexMode

    init(_ path: String, defaults: UserDefaults = .standard) {
      self.path = path
      key = ProjectMode.key(path)
      original = key.map { ProjectMode.saved($0, session: "", defaults: defaults) } ?? .readOnly
      mode = original
    }

    // Don't grant a replacement folder permission, or overwrite a concurrent change.
    func save(defaults: UserDefaults = .standard) -> Bool {
      guard let key, ProjectMode.key(path) == key,
        ProjectMode.saved(key, session: "", defaults: defaults) == original else { return false }
      if mode != original { defaults.set(mode.rawValue, forKey: key) }
      defaults.set(path, forKey: FirstRun.folder)
      return true
    }
  }
}

struct Onboarding: View {
  enum Step: Int, CaseIterable { case welcome, connection, preferences }
  @ObservedObject var store: RecentStore
  @Environment(\.dismiss) private var dismiss
  private var motion = InterfaceMotion()
  @State private var step: Step
  @State private var project: FirstRun.Project?
  @State private var confirm = false
  @State private var changed = false
  @State private var forward = true
  @State private var appeared = false
  @State private var notify = UserDefaults.standard.object(forKey: "Tandem.systemNotifications") as? Bool ?? true

  init(store: RecentStore, step: Step = .welcome) {
    self.store = store
    _step = State(initialValue: step)
  }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 6) {
        ForEach(Step.allCases, id: \.self) { item in
          Capsule().fill(item == step ? Color.accentColor : .secondary.opacity(0.22))
            .frame(width: item == step ? 18 : 6, height: 6)
        }
      }.frame(height: 44).accessibilityElement(children: .ignore)
        .accessibilityLabel("第 \(step.rawValue + 1) 步，共 3 步")
      ZStack {
        Group {
          switch step {
          case .welcome: welcome
          case .connection: ConnectionChecks(store: store)
          case .preferences: preferences
          }
        }.id(step).transition(.asymmetric(insertion: motion.slide(x: forward ? 14 : -14), removal: motion.fade))
      }.frame(maxWidth: .infinity, maxHeight: .infinity)
      HStack {
        Button("跳过") { dismiss() }.buttonStyle(.plain).foregroundStyle(.secondary)
          .keyboardShortcut(.cancelAction).accessibilityIdentifier("onboarding.skip")
        Spacer()
        if step != .welcome {
          Button("上一步") { move(step == .connection ? .welcome : .connection) }
        }
        Button(step == .preferences ? "开始使用" : "继续") {
          switch step {
          case .welcome: move(.connection)
          case .connection:
            move(.preferences)
          case .preferences:
            if let project, project.mode != project.original, project.mode != .readOnly {
              confirm = true
            } else { finish() }
          }
        }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
          .disabled(step == .preferences && project?.key == nil)
          .accessibilityIdentifier("onboarding.next")
      }.controlSize(.large).padding(.vertical, 22)
    }.padding(.horizontal, 32).frame(width: 504, height: 414)
      .onAppear { withAnimation(motion.panel) { appeared = true } }
      .onChange(of: step, initial: true) { _, page in
        if page == .preferences && project == nil { project = FirstRun.Project(FirstRun.directory()) }
      }
      .alert("更改目录默认权限？", isPresented: $confirm) {
        Button("取消", role: .cancel) {}
        Button("设为\(project?.mode.accessName ?? "")", role: project?.mode == .fullAccess ? .destructive : nil) {
          finish()
        }
      } message: {
        if let project {
          Text("\(project.path)\n\(project.mode == .fullAccess ? "Codex 可联网、执行命令、修改或删除目录外的文件。" : "Codex 可以在此目录中直接修改文件。")此权限也适用于该目录下未单独设置权限的会话。")
        }
      }
  }

  private func move(_ destination: Step) {
    forward = destination.rawValue > step.rawValue
    withAnimation(motion.movement) { step = destination }
  }

  private func finish() {
    guard let project, project.save() else {
      self.project = FirstRun.Project(project?.path ?? FirstRun.directory())
      changed = true
      return
    }
    UserDefaults.standard.set(notify, forKey: "Tandem.systemNotifications")
    dismiss()
  }

  private var welcome: some View {
    VStack(spacing: 12) {
      Image(nsImage: NSApp.applicationIconImage).resizable().scaledToFit()
        .frame(width: 108, height: 108).accessibilityHidden(true)
        .opacity(appeared ? 1 : 0).offset(y: appeared || motion.reduced ? 0 : 6)
      Text("欢迎使用 Tandem").font(.system(size: 28, weight: .bold)).accessibilityAddTraits(.isHeader)
      Text("在 Mac 上用 Codex 继续之前的对话，\n或选一个项目，开始新任务。")
        .font(.body).lineSpacing(4).foregroundStyle(.secondary).multilineTextAlignment(.center)
    }
  }

  private func chooseDirectory() {
    let panel = NSOpenPanel()
    panel.title = "选择默认工作目录"
    panel.prompt = "选择"
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.canCreateDirectories = true
    if let project { panel.directoryURL = URL(fileURLWithPath: project.path, isDirectory: true) }
    if panel.runModal() == .OK, let url = panel.url {
      project = FirstRun.Project(url.path)
      changed = false
    }
  }

  @ViewBuilder private var preferences: some View {
    if let project {
      VStack(alignment: .leading, spacing: 12) {
        Text("准备开始").font(.title.bold()).accessibilityAddTraits(.isHeader)
        HStack {
          Label("默认工作目录", systemImage: "folder")
          Spacer()
          Button(action: chooseDirectory) {
            Text(verbatim: FirstRun.label(project.path)).lineLimit(1).truncationMode(.middle).frame(maxWidth: 245)
          }.help(project.path).accessibilityIdentifier("onboarding.folder")
        }
        HStack {
          Label("目录默认权限", systemImage: project.mode.accessIcon)
          Spacer()
          Picker("目录默认权限", selection: Binding(get: { project.mode }, set: { self.project?.mode = $0 })) {
            ForEach(CodexMode.allCases) { mode in Text(mode.accessName).tag(mode) }
          }.labelsHidden().fixedSize().disabled(project.key == nil)
        }
        if project.key == nil {
          Text("此目录不可用，请重新选择。").foregroundStyle(.orange)
        } else if changed {
          Text("目录或权限已改变，请核对后再保存。").foregroundStyle(.orange)
        } else {
          Text(project.mode.accessDetail).foregroundStyle(.secondary).font(.callout)
        }
        HStack {
          Label("后台任务完成时通知我", systemImage: "bell")
          Spacer()
          if store.alertsAllowed {
            Toggle("后台系统通知", isOn: $notify).labelsHidden().toggleStyle(.switch)
          } else {
            Button("设置通知…") {
              store.notificationError = nil
              store.completionAlerts.configure()
            }
          }
        }
        .onChange(of: store.alertsAllowed) { _, allowed in if allowed { notify = true } }
        if let error = store.notificationError {
          Text(verbatim: error).lineLimit(1).font(.caption).foregroundStyle(.secondary).help(error)
        }
        Divider()
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
          GridRow { shortcut("⌘ N", "新建对话"); shortcut("⌘ K", "搜索会话") }
          GridRow { shortcut("⌘ 1–9", "切换会话"); shortcut("/", "命令面板") }
        }
      }
    }
  }

  private func shortcut(_ keys: String, _ title: String) -> some View {
    HStack {
      Text(keys).font(.callout.weight(.medium)).frame(minWidth: 52, minHeight: 22)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
      Text(title).foregroundStyle(.secondary)
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
}

private struct ConnectionChecks: View {
  @ObservedObject var store: RecentStore
  private enum CLI: String {
    case ready = "已安装", nodeMissing = "缺少 Node.js", missing = "未找到"
  }
  @State private var cli: CLI?
  @State private var attempt = 0
  @State private var copied = false
  @State private var showPathHelp = false

  private var account: String {
    switch store.login {
    case .chatGPT: "ChatGPT 已登录"
    case .apiKey: "使用 API 密钥"
    case .other: "已登录"
    case .notRequired: "无需登录"
    case .signedOut: "未登录"
    case nil: "未确认"
    }
  }

  var body: some View {
    let online = store.indexConnected
    let verified = online && store.login != nil
    let checking = !verified && store.loading
    let loginNeeded = store.login == .signedOut
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Text("连接 Codex").font(.title.bold()).accessibilityAddTraits(.isHeader)
        Spacer()
        Button("重新检测") {
          cli = nil
          copied = false
          attempt += 1
          store.restart()
        }.disabled(checking || cli == nil)
      }
      VStack(spacing: 0) {
        row("terminal", "Codex CLI", cli?.rawValue ?? "", ok: cli == .ready, pending: cli == nil)
        Divider()
        row("cable.connector", "本机服务", online ? (store.indexShared ? "共享连接" : "独立连接") : "未连接",
          ok: online, pending: checking && !online, blocked: cli != .ready)
        Divider()
        row("person.crop.circle", "账号", verified ? account : "未确认",
          ok: verified && !loginNeeded, pending: checking, blocked: !verified)
        Divider()
        row("clock", "最近会话", verified ? (store.rows.isEmpty ? "暂无会话" : "已载入 \(store.rows.count) 条") : "未读取",
          ok: verified, pending: checking, blocked: !verified)
      }.padding(.horizontal, 14).background(.quaternary.opacity(0.48), in: RoundedRectangle(cornerRadius: 14))
      Group {
        if cli == .nodeMissing {
          Link("安装 Node.js 后重新检测 ↗", destination: URL(string: "https://nodejs.org/")!)
        } else if cli == .missing {
          HStack(spacing: 12) {
            Link("查看 Codex CLI 安装说明 ↗", destination: URL(string: "https://github.com/openai/codex#quickstart")!)
            Button("已安装但未找到？") { showPathHelp = true }
              .accessibilityHint("查看 Codex CLI 路径设置说明")
              .popover(isPresented: $showPathHelp) {
                Text("如果 Codex CLI 安装在其他目录，请在 ~/.local/bin 中创建名为 codex 的符号链接，指向已安装的 codex 可执行文件，然后点“重新检测”。")
                  .textSelection(.enabled).frame(width: 280).fixedSize(horizontal: false, vertical: true).padding()
              }
          }
        } else if verified && loginNeeded {
          HStack {
            Text("在终端运行 codex login，然后重新检测。")
            Button(copied ? "已复制" : "复制命令") {
              NSPasteboard.general.clearContents()
              copied = NSPasteboard.general.setString("codex login", forType: .string)
            }
          }
        } else if !verified && !checking {
          Text(store.failure ?? "请检查本机 Codex 服务后重试。")
        } else {
          Text("沿用本机 Codex 配置，无需在 Tandem 中输入密钥。").foregroundStyle(.secondary)
        }
      }.font(.callout).frame(height: 30, alignment: .leading)
    }.task(id: attempt) {
      let result: CLI
      do {
        _ = try await AgentExecutable.locate(.codex)
        result = .ready
      } catch AgentExecutable.Missing.node { result = .nodeMissing }
      catch { result = .missing }
      if !Task.isCancelled { cli = result }
    }
  }

  private func row(_ icon: String, _ title: String, _ value: String, ok: Bool, pending: Bool, blocked: Bool = false) -> some View {
    HStack {
      Label(title, systemImage: icon)
      Spacer()
      if pending {
        ProgressView().controlSize(.small).accessibilityLabel("检测中")
      } else {
        Text(value).foregroundStyle(.secondary)
        if blocked && !ok {
          Image(systemName: "minus.circle").foregroundStyle(.tertiary).accessibilityHidden(true)
        } else {
          Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle")
            .foregroundStyle(ok ? Color.green : .orange).accessibilityHidden(true)
        }
      }
    }.frame(height: 43).accessibilityElement(children: .combine)
  }
}
