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

struct PreferencesPane: View {
  enum Page: String, CaseIterable {
    case general = "通用", reading = "阅读与搜索", display = "性能", updates = "关于与更新"
    var icon: String {
      switch self {
      case .general: "gearshape"
      case .reading: "text.magnifyingglass"
      case .display: "speedometer"
      case .updates: "arrow.down.circle"
      }
    }
  }
  @State var page: Page
  @ObservedObject var updates: TandemUpdater
  @ObservedObject var sampler: SessionSampler
  @ObservedObject var model: Model
  var startSample: () -> Void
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

  var body: some View {
    HStack(spacing: 0) {
      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 8) {
          Image(systemName: "square.3.layers.3d").font(.system(size: 20, weight: .semibold)).foregroundStyle(.blue)
          Text("Tandem").font(.system(size: 18, weight: .bold))
        }.padding(.horizontal, 9).padding(.vertical, 16)
        ForEach(Page.allCases, id: \.self) { item in
          Button { page = item } label: {
            HStack(spacing: 9) {
              Image(systemName: item.icon).frame(width: 20)
              Text(item.rawValue).lineLimit(1)
              Spacer()
              if item == .updates && updates.pending != nil {
                Circle().fill(.blue).frame(width: 7, height: 7)
              }
            }.padding(.horizontal, 10).frame(height: 34)
              .background(Color.accentColor.opacity(page == item ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 9))
              .contentShape(Rectangle())
          }.buttonStyle(.plain).accessibilityAddTraits(page == item ? .isSelected : [])
        }
        Spacer()
        Text("Tandem " + TandemUpdater.version).foregroundStyle(.secondary).font(.caption)
          .padding(.leading, 10).padding(.bottom, 16)
      }.padding(.horizontal, 12).frame(width: 173)
        .background(.regularMaterial)
      Divider()
      VStack(alignment: .leading, spacing: 0) {
        Text(page.rawValue).font(.title2.bold()).padding(.horizontal, 21).padding(.top, 20)
        Form {
          switch page {
          case .general: general
          case .reading: reading
          case .display: performance
          case .updates: release
          }
        }.formStyle(.grouped).id(page)
      }
    }
    .frame(minWidth: 660, minHeight: 480)
    .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
    .environment(\.locale, Locale(identifier: "zh_CN"))
  }

  @ViewBuilder private var general: some View {
    Section("界面") {
      Picker("外观", selection: $appearance) {
        Text("跟随系统").tag("system")
        Text("浅色").tag("light")
        Text("深色").tag("dark")
      }.onChange(of: appearance) { _, value in TandemAppearance.apply(value) }
      Picker("侧栏", selection: $sidebar) {
        Text("按窗口宽度").tag(0)
        Text("展开").tag(1)
        Text("收起").tag(-1)
      }
      Picker("发送消息", selection: $commandReturn) {
        Text("回车 ↩").tag(false)
        Text("⌘↩").tag(true)
      }
      Text(commandReturn ? "回车换行，⌘↩ 发送。" : "⇧↩ 或 ⌥↩ 换行，回车发送。").font(.caption).foregroundStyle(.secondary)
    }
    Section("任务提醒") {
      Toggle("应用内完成提示", isOn: $banner)
      Toggle("后台系统通知", isOn: $system)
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
