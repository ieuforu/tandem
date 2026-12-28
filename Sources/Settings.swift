import SwiftUI
#if LIVE
  @testable import TandemCore
#endif

enum TandemAppearance {
  @MainActor static func apply(_ choice: String) {
    switch choice {
    case "light": NSApp.appearance = NSAppearance(named: .aqua)
    case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
    default: NSApp.appearance = nil
    }
  }
}

private struct SettingsSidebar: NSViewRepresentable {
  func makeNSView(context: Context) -> NSVisualEffectView {
    let sidebar = NSVisualEffectView()
    sidebar.material = .sidebar
    sidebar.blendingMode = .behindWindow
    return sidebar
  }
  func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

struct PreferencesPane: View {
  enum Page: String, CaseIterable {
    case general = "通用", reading = "阅读与搜索", display = "性能", updates = "关于与更新"
    var icon: String {
      switch self {
      case .general: "gear"
      case .reading: "text.magnifyingglass"
      case .display: "speedometer"
      case .updates: "arrow.down.circle"
      }
    }
    var tint: Color {
      switch self {
      case .general: .gray
      case .reading: .blue
      case .display: .orange
      case .updates: .indigo
      }
    }
    var summary: String {
      switch self {
      case .general: "自定 Tandem 的外观、消息发送方式和任务提醒。"
      case .reading: "管理代码行号、阅读位置和会话搜索范围。"
      case .display: "调整流式回复的更新频率，测量会话滚动时的表现。"
      case .updates: "查看 Tandem 版本，管理更新检查与安装方式。"
      }
    }
    func matches(_ term: String) -> Bool {
      let keywords: String
      switch self {
      case .general:
        keywords = "界面 增强玻璃效果 Liquid Glass 浅色 深色 跟随系统 侧栏 回车 换行 发送消息 应用内完成提示 后台系统通知"
      case .reading:
        keywords = "显示代码行号 恢复阅读位置 清除 历史会话正文 全文搜索 已归档 本机存储 草稿 附件 工作区 访达"
      case .display:
        keywords = "更新频率上限 120 Hz 60 Hz 30 Hz 刷新率 采样 报告 CPU 内存"
      case .updates:
        keywords = "版本 自动检查 下载 退出 安装 更新来源 GitHub"
      }
      return (rawValue + " " + summary + " " + keywords).localizedCaseInsensitiveContains(term)
    }
  }
  @State var page: Page
  @ObservedObject var updates: TandemUpdater
  @ObservedObject var sampler: SessionSampler
  @ObservedObject var model: Model
  var startSample: () -> Void
  @AppStorage("Tandem.enhancedGlass") private var enhancedGlass = false
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.colorSchemeContrast) private var contrast
  @AppStorage("Tandem.appearance") private var appearance = "system"
  @AppStorage("Tandem.recents.visibility") private var sidebar = 0
  @AppStorage("Tandem.commandReturn") private var commandReturn = false
  @AppStorage("Tandem.systemNotifications") private var system = true
  @AppStorage("Tandem.inAppNotifications") private var banner = true
  @AppStorage("Tandem.showCodeNumbers") private var numbers = false
  @AppStorage("Tandem.restoreReading") private var restore = true
  @AppStorage("Tandem.search.fullText") private var fullText = true
  @AppStorage("Tandem.search.archived") private var archived = true
  @AppStorage("Tandem.streamRate") private var rate = 0
  @AppStorage("Tandem.autoUpdate") private var automatic = false
  @AppStorage("Tandem.installOnQuit") private var onQuit = false
  @State private var clearPositions = false
  @State private var clearPositionsFailed = false

  @State private var query = ""
  @State private var back: [Page] = []
  @State private var forward: [Page] = []
  @FocusState private var searching: Bool

  private var systemLimitsGlass: Bool { reduceTransparency || contrast == .increased }

  private var matches: [Page] {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    return Page.allCases.filter { term.isEmpty || $0.matches(term) }
  }

  private func select(_ item: Page) {
    searching = false
    query = ""
    guard item != page else { return }
    back.append(page)
    forward.removeAll()
    page = item
  }

  static func configure(_ panel: NSWindow) {
    panel.styleMask.insert(.fullSizeContentView)
    panel.titlebarAppearsTransparent = true
    panel.titleVisibility = .hidden
    panel.titlebarSeparatorStyle = .none
    panel.contentMinSize = NSSize(width: 660, height: 480)
  }

  private var search: some View {
    HStack(spacing: 6) {
      Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
      TextField("搜索设置", text: $query, prompt: Text("搜索设置").foregroundColor(.secondary)).textFieldStyle(.plain)
        .accessibilityIdentifier("settings.search")
        .focused($searching)
        .onSubmit { if let first = matches.first { select(first) } }
        .onExitCommand { query = ""; searching = false }
      if !query.isEmpty {
        Button { query = ""; searching = true } label: {
          Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
        }.buttonStyle(.plain).accessibilityLabel("清除搜索")
      }
    }
    .padding(.horizontal, 10).frame(height: 30)
    .background { glassCapsule }
    .overlay(Capsule().strokeBorder(searching ? Color.accentColor : Color.clear, lineWidth: 2))
    .contentShape(Capsule()).onTapGesture { searching = true }
  }

  @ViewBuilder private var glassCapsule: some View {
    if #available(macOS 26, *), !systemLimitsGlass {
      Capsule().fill(Color.primary.opacity(0.025)).glassEffect(.regular, in: Capsule())
    } else {
      Capsule().fill(Color(nsColor: .controlBackgroundColor))
        .overlay(Capsule().strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
    }
  }

  private var navigation: some View {
    VStack(alignment: .leading, spacing: 0) {
      search.padding(.horizontal, 10).padding(.top, 60)
      HStack(spacing: 8) {
        Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 44, height: 44)
        VStack(alignment: .leading, spacing: 2) {
          Text("Tandem").font(.headline)
          Text("版本 " + TandemUpdater.version).font(.callout).foregroundStyle(.secondary)
        }
      }.padding(.horizontal, 14).padding(.vertical, 14)
      ScrollView {
        VStack(spacing: 1) {
          ForEach(matches, id: \.self) { item in
            let selected = page == item
            Button { select(item) } label: {
              HStack(spacing: 8) {
                tile(item.icon, item.tint)
                Text(item.rawValue).fontWeight(selected ? .semibold : .regular)
                Spacer()
                if item == .updates && updates.pending != nil {
                  Circle().fill(selected ? Color.white : Color.accentColor).frame(width: 7, height: 7)
                }
              }
              .foregroundStyle(selected ? Color.white : Color.primary)
              .padding(.horizontal, 9).frame(height: 33)
              .background(selected ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 8))
              .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
          }
          if matches.isEmpty {
            Text("没有匹配的设置").foregroundStyle(.secondary).padding(.vertical, 10)
          }
        }.padding(.horizontal, 10)
      }
    }.frame(width: 218)
      .background {
        if systemLimitsGlass {
          Color(nsColor: .windowBackgroundColor)
        } else {
          SettingsSidebar()
          if #available(macOS 26, *), enhancedGlass {
            Rectangle().fill(.clear).glassEffect(.regular, in: Rectangle())
          }
        }
      }
  }

  private func tile(_ symbol: String, _ tint: Color, size: CGFloat = 20) -> some View {
    Image(systemName: symbol)
      .font(.system(size: size * 0.69, weight: .medium))
      .foregroundStyle(.white)
      .frame(width: size, height: size)
      .background(tint.gradient, in: RoundedRectangle(cornerRadius: size * 0.24))
      .shadow(color: .black.opacity(0.13), radius: size * 0.04, y: size * 0.05)
      .accessibilityHidden(true)
  }

  private func arrow(_ previous: Bool) -> some View {
    let title = previous ? "后退" : "前进"
    return Button {
      searching = false
      query = ""
      if previous, let target = back.popLast() {
        forward.append(page)
        page = target
      } else if !previous, let target = forward.popLast() {
        back.append(page)
        page = target
      }
    } label: {
      Image(systemName: previous ? "chevron.left" : "chevron.right")
        .font(.system(size: 15, weight: .medium)).frame(width: 36, height: 36).contentShape(Rectangle())
    }.buttonStyle(.plain).disabled(previous ? back.isEmpty : forward.isEmpty)
      .accessibilityLabel(title).help(title)
      .keyboardShortcut(previous ? "[" : "]", modifiers: .command)
  }

  private var toolbar: some View {
    HStack(spacing: 0) {
      arrow(true)
      Divider().frame(height: 19)
      arrow(false)
    }.background { glassCapsule }
      .padding(.leading, 10).frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
  }

  var body: some View {
    HStack(spacing: 0) {
      navigation
      Color.primary.opacity(0.12).frame(width: 0.5)
      VStack(spacing: 0) {
        toolbar
        Divider()
        Form {
          Section {
            VStack(spacing: 4) {
              tile(page.icon, page.tint, size: 46).padding(.bottom, 7)
              Text(page.rawValue).font(.title.bold()).accessibilityAddTraits(.isHeader)
              Text(page.summary).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity).padding(.vertical, 13)
          }
          switch page {
          case .general: general
          case .reading: reading
          case .display: performance
          case .updates: release
          }
        }.formStyle(.grouped).scrollContentBackground(.hidden).settingsActions().id(page)
      }.background(Color(nsColor: .textBackgroundColor))
    }
    .frame(minWidth: 660, minHeight: 480)
    .ignoresSafeArea(.container, edges: .top)
    .environment(\.locale, Locale(identifier: "zh_CN"))
  }

  private func setting(_ title: String, _ icon: String, _ color: Color) -> some View {
    HStack(spacing: 10) {
      tile(icon, color)
      Text(title)
    }.frame(minHeight: 28)
  }

  @ViewBuilder private var general: some View {
    Section("界面") {
      LabeledContent {
        Picker("外观", selection: $appearance) {
          Text("跟随系统").tag("system")
          Text("浅色").tag("light")
          Text("深色").tag("dark")
        }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 240)
      } label: { setting("外观", "circle.lefthalf.filled", .black) }
      .onChange(of: appearance) { _, value in TandemAppearance.apply(value) }
      if #available(macOS 26, *) {
        Toggle(isOn: $enhancedGlass) { setting("增强玻璃效果", "square.on.square", .cyan) }
          .accessibilityIdentifier("settings.enhancedGlass")
          .help("减少侧栏和工具栏的底色，使用原生 Liquid Glass 交互效果")
        if enhancedGlass && systemLimitsGlass {
          Text("系统已开启降低透明度或增强对比度，暂时使用标准样式。")
            .font(.caption).foregroundStyle(.secondary)
        }
      }
      Picker(selection: $sidebar) {
        Text("按窗口宽度").tag(0)
        Text("展开").tag(1)
        Text("收起").tag(-1)
      } label: { setting("侧栏", "sidebar.left", .blue) }
      Picker(selection: $commandReturn) {
        Text("回车 ↩").tag(false)
        Text("⌘↩").tag(true)
      } label: { setting("发送消息", "paperplane.fill", .green) }
      Text(commandReturn ? "回车换行，⌘↩ 发送。" : "⇧↩ 或 ⌥↩ 换行，回车发送。").font(.caption).foregroundStyle(.secondary)
    }
    Section("任务提醒") {
      Toggle(isOn: $banner) { setting("应用内完成提示", "checkmark.circle", .green) }
      Toggle(isOn: $system) { setting("后台系统通知", "bell.fill", .red) }
      Button("打开系统通知设置…") {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
          NSWorkspace.shared.open(url)
        }
      }
    }
  }
  @ViewBuilder private var reading: some View {
    Section("阅读") {
      Toggle("显示代码行号", isOn: $numbers)
      Toggle("重启后恢复阅读位置", isOn: $restore)
      Button("清除已保存的阅读位置…") { clearPositions = true }
        .alert("清除这台 Mac 上保存的阅读位置？", isPresented: $clearPositions) {
          Button("取消", role: .cancel) {}
          Button("清除", role: .destructive) { clearPositionsFailed = !model.readingStore.clear() }
        } message: { Text("会话、草稿和图片都会保留。") }
      if clearPositionsFailed {
        Text("未能清除阅读位置。请检查工作区目录和写入权限后重试。")
          .font(.caption).foregroundStyle(.red)
      }
    }
    Section("搜索") {
      Toggle("搜索历史会话正文", isOn: $fullText)
      Toggle("包含已归档的会话", isOn: $archived).disabled(!fullText)
      Text("⌘F 查找当前对话中已加载的消息。⌘K 通过本机 Codex 搜索当前账号的历史，不额外保存正文索引。")
        .font(.caption).foregroundStyle(.secondary)
    }
    Section("本机存储") {
      Button("在访达中显示工作区…") {
        NSWorkspace.shared.activateFileViewerSelecting([model.storage])
      }
      Text("草稿和附件保存在本机工作区，未加密。").font(.caption).foregroundStyle(.secondary)
    }
  }
  @ViewBuilder private var performance: some View {
    Section("流式回复") {
      Picker("更新频率上限", selection: $rate) {
        Text("自动，最高 120 Hz").tag(0)
        Text("60 Hz").tag(60)
        Text("30 Hz").tag(30)
      }
      Text("自动模式跟随当前屏幕。低电量或高热时降到 30 Hz，空闲时暂停。滚动由 macOS 控制。")
        .font(.caption).foregroundStyle(.secondary)
    }
    Section("测量本次会话") {
      Text("在长会话中快速上翻，松手等惯性停止，再反向滚动。请保持窗口在前台。")
      Button(sampler.active ? "采样中…" : "开始 20 秒采样", action: startSample)
        .disabled(sampler.active || model.chat == nil)
      if !sampler.report.isEmpty {
        Text(sampler.report).font(.caption.monospacedDigit()).textSelection(.enabled)
        Button("复制报告") {
          NSPasteboard.general.clearContents()
          NSPasteboard.general.setString(sampler.report, forType: .string)
        }
      }
      Text("仅在本机统计显示回调、滚动阶段、CPU 和内存。不会记录会话正文。")
        .font(.caption).foregroundStyle(.secondary)
    }
  }
  @ViewBuilder private var release: some View {
    Section {
      HStack(spacing: 12) {
        Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: 54, height: 54)
        VStack(alignment: .leading, spacing: 3) {
          Text("Tandem").font(.title3.bold())
          Text("版本 " + TandemUpdater.version + " · Apple Silicon").foregroundStyle(.secondary)
        }
      }
      let configurable = updates.available && !updates.installing && !updates.relaunchRequired
      Toggle("每天自动检查并下载更新", isOn: $automatic).disabled(!configurable)
        .onChange(of: automatic) { _, enabled in if enabled { updates.check() } else { onQuit = false } }
      Toggle("正常退出且没有任务时自动安装", isOn: $onQuit).disabled(!automatic || !configurable)
      HStack(alignment: .top) {
        if updates.busy { ProgressView().controlSize(.small) }
        Text(updates.statusMessage).textSelection(.enabled).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      if updates.available && !updates.relaunchRequired {
        HStack {
          if updates.pending != nil {
            Button("退出并安装更新") { updates.apply(running: model.tabs.contains(where: { $0.running })) }
            Button("重新检查") { updates.check() }
          } else {
            Button("检查更新") { updates.check() }
          }
        }.disabled(!updates.canCheck)
      }
      if let previous = updates.previous {
        Button("显示上一版本") { NSWorkspace.shared.activateFileViewerSelecting([previous]) }
          .disabled(updates.installing)
      }
    }
    Section("更新来源") {
      Text("通过本机已登录的 GitHub CLI，获取 ieuforu/tandem 的 main 分支上手动触发并成功生成的 macOS 安装包。下载和签名校验通过后，按设置在退出时安装并保留上一版。").font(.caption)
      Link("查看构建记录", destination: URL(string: "https://github.com/ieuforu/tandem/actions/workflows/macos.yml?query=branch%3Amain+event%3Aworkflow_dispatch+status%3Asuccess")!)
    }
  }
}

private extension View {
  @ViewBuilder func settingsActions() -> some View {
    if #available(macOS 26, *) {
      self.buttonStyle(SettingsGlassButton())
    } else {
      self.buttonStyle(.bordered)
    }
  }
}

@available(macOS 26, *)
private struct SettingsGlassButton: ButtonStyle {
  @Environment(\.isEnabled) private var enabled

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .foregroundStyle(Color(nsColor: .labelColor))
      .padding(.horizontal, 12).frame(minHeight: 28)
      .background {
        Capsule().fill(Color.primary.opacity(configuration.isPressed ? 0.10 : 0.04))
          .glassEffect(.regular.interactive(), in: Capsule())
      }
      .contentShape(Capsule())
      .opacity(enabled ? 1 : 0.45)
  }
}
