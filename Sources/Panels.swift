import SwiftUI

#if LIVE
  @testable import TandemCore
#endif

struct WeekButton: View {
  @ObservedObject var meter: Meter
  @State private var presented = false
  var body: some View {
    Button {
      presented.toggle()
    } label: {
      HStack {
        Label("Codex 用量", systemImage: "chart.bar").foregroundStyle(Color(nsColor: .labelColor))
        Spacer()
        if let limit = meter.limits.first(where: { $0.minutes == 10080 }) {
          Text("\(limit.used)%").monospacedDigit().foregroundStyle(.secondary)
        } else {
          Image(systemName: "chevron.right").font(.caption2)
        }
      }.padding(.horizontal, 11).frame(height: 32).contentShape(Rectangle())
    }.buttonStyle(.plain).help("Codex 周额度、账号近 30 天和本机近 7 天用量")
      .popover(isPresented: $presented, arrowEdge: .trailing) {
        WeekPanel(meter: meter)
      }
  }
}
#if !LEGACY_MONTH
private struct AccountChart: View {
  let month: AccountMonth
  @State private var selected: String?

  var body: some View {
    let days = month.days
    let peak = days.compactMap(\.tokens).max() ?? 0
    let focus = days.first { $0.id == selected } ?? days.last { $0.tokens != nil } ?? days[29]
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(days[0].label + " – " + days[29].label)
        Spacer()
        Text("已返回 \(month.reported) / 30 天")
      }.font(.callout).foregroundStyle(.secondary)
      if month.reported > 0 {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
          Text(month.total.formatted()).font(.system(size: 26, weight: .semibold))
          Text("tokens").foregroundStyle(.secondary)
        }.textSelection(.enabled)
      } else {
        Text("这段时间暂无账号用量数据").font(.headline)
      }
      HStack(alignment: .bottom, spacing: 0) {
        ForEach(days) { day in
          let active = day.id == focus.id
          let height = 90 * CGFloat(day.tokens ?? 0) / CGFloat(max(1, peak))
          Button {
            selected = day.id
          } label: {
            RoundedRectangle(cornerRadius: 2)
              .fill(day.tokens == nil ? Color.secondary.opacity(0.35) :
                Color.accentColor.opacity(active ? 1 : 0.52))
              .frame(height: max(3, height)).padding(.horizontal, 1.5)
              .frame(maxWidth: .infinity, minHeight: 96, alignment: .bottom)
              .background(active ? Color.accentColor.opacity(0.10) : .clear)
              .contentShape(Rectangle())
          }.buttonStyle(.plain)
            .onHover { if $0 { selected = day.id } }
            .accessibilityLabel(day.label + " " + (day.tokens.map { $0.formatted() + " tokens" } ?? "未返回"))
        }
      }
      HStack {
        ForEach([0, 6, 12, 18, 24, 29], id: \.self) { index in
          if index != 0 { Spacer() }
          Text(days[index].label)
        }
      }.font(.caption).foregroundStyle(.secondary)
      HStack {
        Text(focus.label).foregroundStyle(.secondary)
        Text(focus.tokens.map { $0.formatted() + " tokens" } ?? "未返回").bold()
        Spacer()
        if peak > 0 && focus.tokens == peak { Text("单日最高").foregroundStyle(Color.accentColor) }
      }.font(.callout)
      Text("仅合计 Codex 账号已返回的日期，灰线表示缺失。Cloud 未单列，本机用量不另加。普通 ChatGPT 和独立 API 的用量无法核实。").font(.caption)
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }.monospacedDigit()
  }
}
#endif
struct WeekPanel: View {
  @State private var local = false
  private var busy: Bool {
    #if LEGACY_MONTH
      meter.loading
    #else
      meter.loading || meter.monthLoading
    #endif
  }
  @ObservedObject var meter: Meter
  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        Text("Codex 用量").font(.title2.bold())
        Spacer()
        if busy { ProgressView().controlSize(.small) }
        Button {
          Task { await meter.refresh() }
          #if !LEGACY_MONTH
            Task { await meter.readMonth() }
          #endif
        } label: {
          Image(systemName: "arrow.clockwise")
            .frame(width: 28, height: 28).contentShape(Circle())
        }.buttonStyle(.plain).background { ChromeSurface(Circle(), interactive: true) }
          .disabled(busy).help("刷新").accessibilityLabel("刷新用量")
      }
      HStack {
        Text("当前账号 · 订阅额度")
        Spacer()
        if let date = meter.updated {
          Text("额度更新于 " + date.formatted(date: .omitted, time: .standard)).monospacedDigit()
        }
      }.font(.callout).foregroundStyle(.secondary)
      #if LEGACY_USAGE
        Text("下次启动 Tandem 后启用后台同步").font(.caption).foregroundStyle(.secondary)
      #else
        if meter.unavailable {
          Label(
            meter.updated == nil ? "当前无法获取额度，稍后自动重试" : "同步暂时失败，显示上次额度",
            systemImage: "exclamationmark.triangle"
          ).font(.caption).foregroundStyle(.orange)
        }
      #endif
      ForEach(meter.limits) { limit in
        VStack(alignment: .leading, spacing: 6) {
          HStack {
            Text(limit.label)
            Spacer()
            Text("已用 \(limit.used)% · 剩余 \(100-limit.used)%").bold()
          }
          ProgressView(value: Double(limit.used), total: 100).tint(.blue)
          if let date = limit.reset {
            Text(
              date.formatted(
                .dateTime.locale(Locale(identifier: "zh_CN")).month().day().hour().minute()) + " 重置"
            ).foregroundStyle(
              .secondary
            ).font(.caption)
          }
        }
      }
      if meter.updated != nil && !meter.loading
        && !meter.limits.contains(where: { $0.minutes == 10080 })
      {
        Text("账号未返回周额度").foregroundStyle(.secondary)
      }
      Divider()
      #if LEGACY_MONTH
        Text("退出并重新打开 Tandem 后可查看账号近 30 天用量。").font(.caption).foregroundStyle(.secondary)
        localUsage
      #else
        Picker("用量来源", selection: $local) {
          Text("账号 · 近 30 天").tag(false)
          Text("本机 · 近 7 天").tag(true)
        }.pickerStyle(.segmented).labelsHidden()
        if local {
          localUsage
        } else if let month = meter.month {
          AccountChart(month: month)
        } else if meter.monthFailed {
          Text("无法读取账号用量，请检查 Codex 登录状态和 CLI 版本后刷新。")
            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
          HStack { ProgressView().controlSize(.small); Text("正在读取账号用量…") }
        }
      #endif
    }.padding(20).frame(width: 420).lineLimit(nil).foregroundStyle(.primary)
    #if !LEGACY_MONTH
      // The shared meter owns the read even when switching popovers mid-request.
      .onChange(of: meter.usageRevision, initial: true) {
        Task { await meter.readMonth() }
      }
    #endif
  }
  @ViewBuilder private var localUsage: some View {
      if let week = meter.week {
        HStack {
          Text("本机近 7 天 · 含今天").font(.headline)
          Spacer()
          #if !LEGACY_USAGE
            if let date = meter.localUpdated {
              Text("统计至 " + date.formatted(date: .omitted, time: .standard)).font(.caption)
                .foregroundStyle(.secondary).monospacedDigit()
            }
          #endif
        }
        Text(week.total.formatted() + " tokens").font(.title2.weight(.semibold)).monospacedDigit()
        HStack(alignment: .bottom, spacing: 6) {
          ForEach(week.days.keys.sorted(), id: \.self) { d in
            let v = week.days[d] ?? 0
            VStack(spacing: 5) {
              Text(v.formatted(.number.notation(.compactName).precision(.fractionLength(0...1))))
                .font(.caption2).lineLimit(1).minimumScaleFactor(0.6)
              RoundedRectangle(cornerRadius: 4).fill(
                Color.accentColor.opacity(Calendar.current.isDateInToday(d) ? 1 : 0.48)
              ).frame(
                height: max(2, 78 * CGFloat(v) / CGFloat(max(1, week.days.values.max() ?? 1))))
              Text(d.formatted(.dateTime.day())).font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity).help(v.formatted() + " tokens")
          }
        }
        Group {
          LabeledContent("输入", value: week.input.formatted())
          LabeledContent("其中缓存命中", value: week.cached.formatted())
          LabeledContent("输出", value: week.output.formatted())
        }.monospacedDigit()
        Text("本机统计含 Codex 会话和归档，涵盖其他客户端与账号，不含 agy。缓存计入输入，订阅额度以服务端为准。").font(.caption)
          .foregroundStyle(
            .secondary
          ).fixedSize(horizontal: false, vertical: true)
        if week.skipped > 0 { Text("未读取 \(week.skipped) 个文件").foregroundStyle(.orange) }
      } else {
        #if LEGACY_USAGE
          Text("点击右上角刷新可读取当前用量").foregroundStyle(.secondary)
        #else
          Text("正在汇总本机近 7 天用量…").foregroundStyle(.secondary)
        #endif
      }
  }
}
#if LEGACY_MESSAGE_QUEUE
// Older live hosts predate the project permission lookup in TandemCore.
@MainActor enum ProjectMode {
  static func key(_ path: String) -> String? {
    let dir = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: dir.path),
      attrs[.type] as? FileAttributeType == .typeDirectory,
      let device = attrs[.systemNumber] as? NSNumber,
      let inode = attrs[.systemFileNumber] as? NSNumber
    else { return nil }
    return "Tandem.codex.mode.v1.\(device).\(inode)." + Data(dir.path.utf8).base64EncodedString()
  }
}
#endif
extension ProjectMode {
  static func choose(_ value: CodexMode, for chat: Chat, defaults: UserDefaults = .standard) {
    guard chat.codex, !chat.running else { return }
    guard let key = key(chat.cwd) else {
      chat.mode = .readOnly
      chat.error = "无法确认工作目录，已使用只读模式。"
      return
    }
    defaults.set(value.rawValue, forKey: key)
    if !chat.sessionID.isEmpty { defaults.set(value.rawValue, forKey: key + "." + chat.sessionID) }
    chat.mode = value
  }
  static func restore(_ chat: Chat, defaults: UserDefaults = .standard) {
    guard chat.codex, !chat.running else { return }
    var mode: CodexMode = .readOnly
    if let key = key(chat.cwd) {
      #if LEGACY_MESSAGE_QUEUE
      if !chat.sessionID.isEmpty, let value = defaults.string(forKey: key + "." + chat.sessionID) {
        mode = CodexMode(rawValue: value) ?? .readOnly
      } else if let value = defaults.object(forKey: key) as? String {
        mode = CodexMode(rawValue: value) ?? .readOnly
      } else if defaults.bool(forKey: key) {
        mode = .workspace
      }
      #else
        mode = saved(key, session: chat.sessionID, defaults: defaults)
      #endif
    }
    if chat.mode != mode { chat.mode = mode }
  }
  static func submit(_ chat: Chat) {
    restore(chat)
    chat.submit()
  }
}

struct ChatControls: View {
  @ObservedObject var chat: Chat
  @State private var pending: CodexMode?
  var body: some View {
    if chat.codex {
      Menu {
        ForEach(CodexMode.allCases) { mode in
          Button {
            if mode == .readOnly || (mode == .workspace && chat.mode == .fullAccess) {
              ProjectMode.choose(mode, for: chat)
            } else if mode != chat.mode {
              pending = mode
            }
          } label: {
            if mode == chat.mode {
              Label(mode.label, systemImage: "checkmark")
            } else {
              Text(mode.label)
            }
          }
        }
      } label: {
        HStack(spacing: 4) {
          Image(
            systemName: chat.mode == .fullAccess
              ? "lock.open.fill" : chat.mode == .workspace ? "folder.badge.gearshape" : "lock")
          Text(chat.mode.label).font(.callout.weight(.medium))
        }.foregroundStyle(
          chat.mode == .fullAccess
            ? Color.orange : chat.mode == .workspace ? Color.accentColor : Color.secondary)
      }
      .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().disabled(chat.running)
      .help(
        chat.mode == .fullAccess
          ? "完全访问 · 可读写项目外文件和联网" : chat.mode == .workspace ? "自动 · 项目内可写" : "只读 · 按需审批"
      )
      .onAppear { ProjectMode.restore(chat) }
      .onChange(of: chat.cwd) { _, _ in
        pending = nil
        ProjectMode.restore(chat)
      }
      .onChange(of: chat.running) { _, running in if !running { ProjectMode.restore(chat) } }
      .alert(item: $pending) { mode in
        let scope =
          mode == .fullAccess
          ? "Codex 可在本机用户权限范围内联网、执行命令及修改或删除项目外的文件，不再请求常规命令审批。"
          : "允许在项目沙盒内运行命令、修改和删除文件。越界操作仍需审批。"
        return Alert(
          title: Text("为此项目开启并记住\(mode.label)？"),
          message: Text("\(chat.cwd)\n\(scope)\n此选择将保存在当前会话，并作为此目录未单独设置权限的会话的默认值。可随时切回只读，运行中的任务不受影响。"),
          primaryButton: .destructive(Text("开启并记住")) { ProjectMode.choose(mode, for: chat) },
          secondaryButton: .cancel(Text("取消")))
      }
    } else {
      Image(systemName: "lock").help("终端沙盒")
    }
  }
}

// Keep the two hit targets independent without adding another toolbar row.
private struct ComposerMenu<Items: View>: View {
  let title: String
  let label: String
  let help: String
  @ViewBuilder let items: () -> Items
  @State private var hovered = false
  @Environment(\.isEnabled) private var enabled

  var body: some View {
    Menu {
      Section { items() } header: { Text(title) }
    } label: {
      Text(verbatim: label).font(.system(size: 13, weight: .medium))
        .lineLimit(1).truncationMode(.middle)
        .padding(.horizontal, 6).frame(minHeight: 28).contentShape(Rectangle())
    }
    .menuStyle(.borderlessButton).menuIndicator(.hidden)
    .fixedSize(horizontal: false, vertical: true)
    .background(.primary.opacity(hovered && enabled ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 9))
    .onHover { hovered = $0 }
    .help(help)
    .accessibilityLabel(title).accessibilityValue(label)
  }
}

struct ModelControl: View {
  @ObservedObject var chat: Chat
  var onSelection: () -> Void = {}
  private var name: String {
    chat.choice?.name
      ?? (chat.selected.isEmpty
        ? (chat.ready ? chat.engine.rawValue : "模型加载中") : chat.selected)
  }
  private var canChange: Bool {
    #if !LEGACY_SESSION_WRITER
      guard !chat.archiving, !chat.requiresAccountConfirmation else { return false }
    #endif
    return chat.ready && !chat.running && !chat.choices.isEmpty && chat.acceptsComposerInput
  }

  func modelBinding(_ id: String) -> Binding<Bool> {
    let original = chat.selected
    return Binding(get: { chat.selected == id }, set: { selected in
      guard selected, canChange, chat.selected == original, id != original,
        let next = chat.choices.first(where: { $0.id == id }) else { return }
      let compatible = chat.codex && next.levels.contains(chat.effort)
      chat.select(id, preferred: compatible ? chat.effort : "")
      onSelection()
    })
  }

  func effortBinding(_ level: String) -> Binding<Bool> {
    let model = chat.selected
    return Binding(get: { chat.effort == level }, set: { selected in
      guard selected, canChange, chat.codex, chat.selected == model, level != chat.effort,
        chat.choice?.levels.contains(level) == true else { return }
      chat.setEffort(level)
      onSelection()
    })
  }

  var body: some View {
    HStack(spacing: 2) {
      ComposerMenu(title: "模型", label: name, help: "\(name)\n切换模型") {
        ForEach(chat.choices) { choice in
          Toggle(isOn: modelBinding(choice.id)) { Text(verbatim: choice.name) }
        }
      }
      .accessibilityIdentifier("composer.model")
      if chat.codex, let levels = chat.choice?.levels, !levels.isEmpty {
        Rectangle().fill(.primary.opacity(0.15)).frame(width: 1, height: 12).accessibilityHidden(true)
        ComposerMenu(title: "推理强度", label: chat.effort.isEmpty ? "强度" : chat.effort,
          help: "\(chat.effortLabel)\n调整推理强度") {
          ForEach(levels, id: \.self) { level in
            Toggle(isOn: effortBinding(level)) { Text(verbatim: level) }
          }
        }
        .accessibilityIdentifier("composer.effort")
        .layoutPriority(1)
      }
    }.disabled(!chat.ready || chat.running || chat.choices.isEmpty)
  }
}

struct UsageStrip: View {
  @ObservedObject var chat: Chat
  @ObservedObject var meter: Meter
  @State private var show = false
  static func durationLabel(_ minutes: Int) -> String {
    if minutes.isMultiple(of: 1440) { return "\(minutes / 1440)d" }
    if minutes.isMultiple(of: 60) { return "\(minutes / 60)h" }
    return "\(minutes)m"
  }
  static func contextPercent(used: Int, capacity: Int) -> Int? {
    guard used >= 0, capacity > 0 else { return nil }
    // A malformed log or a smaller model window can report usage above
    // capacity. Bound the conversion and keep the raw counts in the tooltip.
    return used >= capacity ? 100 : Int(100 * Double(used) / Double(capacity))
  }
  private func segments(_ fraction: Double, warning: Bool) -> some View {
    Canvas { context, size in
      let filled = min(1, max(0, fraction)) * 5
      for i in 0..<5 {
        let rect = CGRect(x: CGFloat(i) * 8, y: 0, width: 6, height: size.height)
        let bar = Path(roundedRect: rect, cornerRadius: 1.5)
        context.fill(bar, with: .color(.secondary.opacity(0.2)))
        let part = min(1, max(0, filled - Double(i)))
        if part > 0 {
          var layer = context
          layer.clip(to: Path(CGRect(x: rect.minX, y: 0, width: rect.width * part, height: rect.height)))
          layer.fill(bar, with: .color(warning ? .orange : .secondary))
        }
      }
    }.frame(width: 38, height: 7).accessibilityHidden(true)
  }
  private var quotaHelp: String {
    meter.limits.isEmpty ? "查看 Codex 账号与本机用量" : meter.limits.map { limit in
      let reset = limit.reset.map { " · " + $0.formatted(date: .abbreviated, time: .shortened) + " 重置" } ?? ""
      return "\(limit.label)已用 \(limit.used)%，剩余 \(100 - limit.used)%" + reset
    }.joined(separator: "\n")
  }
  @ViewBuilder private func limits(compact: Bool) -> some View {
    HStack(spacing: 6) {
      if meter.limits.isEmpty {
        Label("Codex 用量", systemImage: "chart.bar")
      } else {
        ForEach(meter.limits) { limit in
          let remaining = max(0, min(100, 100 - limit.used))
          HStack(spacing: 6) {
            Text("\(Self.durationLabel(limit.minutes)) 剩余")
            if !compact { segments(Double(remaining) / 100, warning: remaining < 10) }
            Text("\(remaining)%").fontWeight(.medium)
              .foregroundStyle(remaining < 10 ? Color.orange : Color.secondary)
          }
        }
      }
      Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
    }.fixedSize()
  }
  var body: some View {
    HStack(spacing: 6) {
      if let n = chat.contextUsed, let capacity = chat.contextMax,
        let percent = Self.contextPercent(used: n, capacity: capacity) {
        let fraction = Double(n) / Double(capacity)
        HStack(spacing: 6) {
          Text("上下文")
          segments(fraction, warning: fraction > 0.8)
          Text("\(percent)%").fontWeight(.medium)
            .foregroundStyle(fraction > 0.8 ? Color.orange : Color.secondary)
        }.fixedSize().help("上下文已用 \(n.formatted()) / \(capacity.formatted()) tokens")
      } else {
        Text("上下文 —").help("等待引擎返回用量")
      }
      Spacer(minLength: 3)
      if chat.codex {
        Button {
          show = true
        } label: {
          ViewThatFits(in: .horizontal) {
            limits(compact: false)
            limits(compact: true)
            Image(systemName: "chart.bar")
          }
        }.buttonStyle(.plain).help(quotaHelp).popover(isPresented: $show, arrowEdge: .top) {
          WeekPanel(meter: meter)
        }
      } else {
        Text("Antigravity")
      }
    }.font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
      .padding(.horizontal, 16).frame(height: 17)
      .help(chat.tokenTotal.map { "本会话累计 " + $0.formatted() + " tokens" } ?? "用量")
  }
}
