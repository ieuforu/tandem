import Combine
import SwiftUI

#if LIVE
  @testable import TandemCore
#endif

struct WeekButton: View {
  @ObservedObject var meter: Meter
  @State private var presented = false
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    let weekly = meter.limits.first { $0.minutes == 10080 }?.used
    let ink = scheme == .dark
      ? Color(red: 0.64, green: 0.74, blue: 0.88)
      : Color(red: 0.34, green: 0.44, blue: 0.57)
    Button {
      presented.toggle()
    } label: {
      HStack(spacing: 6) {
        ZStack {
          Circle().strokeBorder(ink.opacity(0.28),
            style: StrokeStyle(lineWidth: 1.6, dash: weekly == nil ? [3, 2] : []))
          if let weekly, weekly > 0 {
            Circle().inset(by: 0.8).trim(from: 0, to: CGFloat(weekly) / 100)
              .stroke(ink, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
              .rotationEffect(.degrees(-90))
          }
        }.frame(width: 13, height: 13)
        if let weekly {
          let percent = Text(verbatim: "\(weekly)%").fontWeight(.semibold).foregroundStyle(Color.primary)
          ViewThatFits(in: .horizontal) {
            Text("本周已用 \(percent)").fixedSize()
            Text("已用 \(percent)").fixedSize()
            percent.fixedSize()
          }.monospacedDigit()
        } else {
          ViewThatFits(in: .horizontal) {
            Text("Codex 用量").fixedSize()
            Text("用量")
          }
        }
      }.font(.system(size: 13)).lineLimit(1).padding(.horizontal, 4)
    }.buttonStyle(SidebarFooterStyle())
      .help(weekly.map { "Codex 本周已用 \($0)% · 查看用量明细" } ?? "查看 Codex 账号近 30 天和本机近 7 天用量")
      .accessibilityLabel("Codex 用量")
      .accessibilityValue(weekly.map { "本周已用 \($0)%" } ?? "暂无周额度")
      .popover(isPresented: $presented, arrowEdge: .top) {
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
  // A permission sheet may outlive the directory or the tab that presented it.
  struct Target: Equatable, Identifiable {
    let id: UUID
    let session: String
    let project: String
    let mode: CodexMode
    let account: Int?

    @MainActor init?(_ chat: Chat) {
      guard chat.codex, chat.acceptsComposerInput, !chat.running,
        let key = ProjectMode.key(chat.cwd) else { return nil }
      #if !LEGACY_SESSION_WRITER
        guard !chat.requiresAccountConfirmation, !chat.archiving else { return nil }
      #endif
      id = chat.id
      session = chat.sessionID
      project = key
      mode = chat.mode
      #if LEGACY_MESSAGE_QUEUE
        account = nil
      #else
        account = chat.meter?.account
      #endif
    }
  }

  #if LEGACY_MESSAGE_QUEUE
    static func saved(_ key: String, session: String, defaults: UserDefaults = .standard) -> CodexMode {
      if !session.isEmpty, let value = defaults.string(forKey: key + "." + session) {
        return CodexMode(rawValue: value) ?? .readOnly
      }
      if let value = defaults.object(forKey: key) as? String {
        return CodexMode(rawValue: value) ?? .readOnly
      }
      return defaults.bool(forKey: key) ? .workspace : .readOnly
    }
  #endif

  // First drafts have no server ID. Observe the tab, not the visible composer:
  // thread/start can finish after its view is evicted. The queue checks the
  // per-thread preference before dispatching even the first follow-up.
  // Only the live UI is replaced on reload. Keep the weak map with the host
  // and use Foundation values so a new UI module can read an old selection.
  private typealias Drafts = NSMapTable<Chat, NSMutableDictionary>
  private static let drafts: Drafts = {
    #if LIVE
      let slot = "Tandem.live.draftAccess.v1"
      if let map = Thread.main.threadDictionary[slot] as? Drafts { return map }
    #endif
    let map = Drafts(keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)
    #if LIVE
      Thread.main.threadDictionary[slot] = map
    #endif
    return map
  }()

  private static func trackDraft(_ chat: Chat, project: String, mode: CodexMode, defaults: UserDefaults) {
    let draft: NSMutableDictionary = ["project": project, "mode": mode.rawValue]
    drafts.setObject(draft, forKey: chat)
    let assigned = chat.$sessionID.filter { !$0.isEmpty }
    #if LEGACY_SESSION_WRITER
      let changes = assigned
    #else
      let changes = assigned.merge(with: chat.$requiresAccountConfirmation.filter { $0 }.map { _ in "" })
    #endif
    draft["subscription"] = changes.sink { [weak chat, weak draft] session in
      guard let chat, let draft, drafts.object(forKey: chat) === draft else { return }
      if session.isEmpty {
        // A new login must not inherit an unsent draft's grant or silently
        // lift a read-only restriction via the directory's default.
        draft["mode"] = CodexMode.readOnly.rawValue
        if !chat.running { chat.mode = .readOnly }
        return
      }
      drafts.removeObject(forKey: chat)
      // @Published emits before the original property is set.
      guard !chat.ended, draft["mode"] as? String == chat.mode.rawValue,
        key(chat.cwd) == project else { return }
      defaults.set(chat.mode.rawValue, forKey: project + "." + session)
    }
  }

  @discardableResult
  static func choose(_ value: CodexMode, for chat: Chat, target: Target, remember: Bool = false,
                     defaults: UserDefaults = .standard) -> Bool {
    guard Target(chat) == target else { return false }
    let key = target.project
    if chat.sessionID.isEmpty {
      trackDraft(chat, project: key, mode: value, defaults: defaults)
    } else {
      defaults.set(value.rawValue, forKey: key + "." + chat.sessionID)
    }
    if remember { defaults.set(value.rawValue, forKey: key) }
    chat.mode = value
    return true
  }

  static func restore(_ chat: Chat, defaults: UserDefaults = .standard) {
    guard chat.codex, !chat.running else { return }
    let key = key(chat.cwd)
    let mode: CodexMode
    if let draft = drafts.object(forKey: chat), chat.sessionID.isEmpty {
      if draft["project"] as? String == key {
        mode = (draft["mode"] as? String).flatMap(CodexMode.init(rawValue:)) ?? .readOnly
      } else {
        mode = .readOnly
        if let key { trackDraft(chat, project: key, mode: mode, defaults: defaults) }
      }
    } else {
      drafts.removeObject(forKey: chat)
      mode = key.map { saved($0, session: chat.sessionID, defaults: defaults) } ?? .readOnly
    }
    if chat.mode != mode { chat.mode = mode }
  }

  static func submit(_ chat: Chat) {
    let displayed = chat.mode
    restore(chat)
    if chat.codex, chat.mode != displayed, chat.mode != .readOnly, displayed != .fullAccess {
      chat.error = "目录权限已变化，请核对当前访问权限后再发送。"
      return
    }
    chat.submit()
  }
}

private extension CodexMode {
  var accessName: String { self == .workspace ? "目录内可写" : label }
  var accessIcon: String {
    switch self {
    case .readOnly: "lock"
    case .workspace: "folder"
    case .fullAccess: "lock.open"
    }
  }
  var accessTint: Color {
    switch self {
    case .readOnly: .secondary
    case .workspace: .accentColor
    case .fullAccess: .orange
    }
  }
  var accessDetail: String {
    switch self {
    case .readOnly: "修改文件前需批准"
    case .workspace: "联网或写入目录外需批准"
    case .fullAccess: "可联网、修改目录外的文件"
    }
  }
}

private struct AccessRow: View {
  let mode: CodexMode
  let selected: Bool
  let action: () -> Void
  @State private var hover = false

  var body: some View {
    Button(action: action) {
      HStack(spacing: 9) {
        Image(systemName: mode.accessIcon).font(.system(size: 15, weight: .medium))
          .foregroundStyle(mode.accessTint).frame(width: 20)
        VStack(alignment: .leading, spacing: 2) {
          Text(mode.accessName).font(.body.weight(.medium))
          Text(mode.accessDetail).font(.callout).foregroundStyle(.secondary)
        }
        Spacer(minLength: 3)
        if selected {
          Image(systemName: "checkmark").font(.body.bold()).foregroundStyle(Color.accentColor)
        }
      }.padding(8).contentShape(Rectangle())
        .background(.primary.opacity(hover ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 11))
    }.buttonStyle(.plain).onHover { hover = $0 }
      .accessibilityLabel(mode.accessName).accessibilityHint(mode.accessDetail)
      .accessibilityAddTraits(selected ? .isSelected : [])
      .accessibilityIdentifier("composer.access." + mode.rawValue)
  }
}

// Keep a confirmation local to a single presentation. Dismissing it
// must also discard the optional directory grant.
@MainActor @Observable final class AccessRequest: Identifiable {
  let target: ProjectMode.Target
  private(set) var pending: CodexMode?
  var remember = false

  init(_ target: ProjectMode.Target) { self.target = target }

  func select(_ mode: CodexMode, for chat: Chat, defaults: UserDefaults = .standard) {
    guard pending == nil, mode != target.mode, ProjectMode.Target(chat) == target else { return }
    if mode == .readOnly || target.mode == .fullAccess {
      ProjectMode.choose(mode, for: chat, target: target, defaults: defaults)
    } else {
      pending = mode
    }
  }

  func confirm(for chat: Chat, defaults: UserDefaults = .standard) {
    guard let pending else { return }
    if !ProjectMode.choose(pending, for: chat, target: target, remember: remember, defaults: defaults) {
      ProjectMode.restore(chat, defaults: defaults)
    }
    self.pending = nil
  }
}

struct AccessPanel: View {
  @ObservedObject var chat: Chat
  @Bindable var request: AccessRequest
  let defaults: UserDefaults
  let close: () -> Void
  private var target: ProjectMode.Target { request.target }

  private var directory: String {
    let path = (chat.cwd as NSString).abbreviatingWithTildeInPath
    return path == "~" ? "主目录（~）" : path
  }

  private var options: some View {
    let saved = ProjectMode.saved(target.project, session: "", defaults: defaults)
    return VStack(spacing: 0) {
      HStack {
        Text("访问权限").fontWeight(.medium).fixedSize()
        Spacer()
        Label(directory, systemImage: "folder").lineLimit(1).truncationMode(.middle).help(chat.cwd)
      }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 9).padding(.vertical, 5)
      ForEach(CodexMode.allCases) { mode in
        AccessRow(mode: mode, selected: mode == target.mode) {
          request.select(mode, for: chat, defaults: defaults)
          if request.pending == nil { close() }
        }
      }
      if saved != .readOnly {
        Divider().padding(.horizontal, 8).padding(.vertical, 5)
        HStack {
          Text("目录默认 · \(saved.accessName)").foregroundStyle(.secondary)
          Spacer()
          Button("恢复只读") {
            guard ProjectMode.Target(chat) == target else { close(); return }
            defaults.set(CodexMode.readOnly.rawValue, forKey: target.project)
            ProjectMode.restore(chat, defaults: defaults)
            close()
          }.buttonStyle(.link).help("将此目录的默认权限恢复为只读，保留单独设置过的会话权限")
        }.font(.callout).padding(.horizontal, 8).padding(.vertical, 4)
      }
    }.padding(7)
  }

  private func confirmation(_ mode: CodexMode) -> some View {
    VStack(alignment: .leading, spacing: 11) {
      HStack(spacing: 8) {
        Image(systemName: mode.accessIcon).foregroundStyle(mode.accessTint)
        Text("开启\(mode.accessName)？")
      }.font(.headline)
      Text(mode == .fullAccess
        ? "Codex 可使用你的系统权限执行命令、联网，也能修改或删除当前目录外的文件。常规命令无需审批。"
        : "Codex 可在当前目录内执行命令、修改或删除文件。联网或写入目录外仍需审批。")
        .fixedSize(horizontal: false, vertical: true)
      Toggle(isOn: $request.remember) {
        VStack(alignment: .leading, spacing: 2) {
          Text("同时设为此目录的默认权限")
          Text(verbatim: directory).font(.caption).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle).help(chat.cwd)
        }
      }.toggleStyle(.checkbox).accessibilityIdentifier("composer.access.remember")
      if request.remember {
        Text("适用于该目录下未单独设置权限的会话。").font(.caption).foregroundStyle(.secondary)
      }
      HStack {
        Spacer()
        Button("取消", action: close).buttonStyle(AccessAction())
          .keyboardShortcut(.cancelAction)
        Button(request.remember ? "开启并记住" : "仅此会话开启", role: mode == .fullAccess ? .destructive : nil) {
          request.confirm(for: chat, defaults: defaults)
          close()
        }.buttonStyle(AccessAction(tint: mode == .fullAccess ? Color(red: 0.78, green: 0.22, blue: 0.19) : .accentColor))
          .accessibilityIdentifier("composer.access.confirm")
      }
    }.padding(15)
  }

  var body: some View {
    Group {
      if let pending = request.pending { confirmation(pending) } else { options }
    }.frame(width: 302).fixedSize(horizontal: false, vertical: true)
  }
}

private struct AccessAction: ButtonStyle {
  var tint: Color?

  func makeBody(configuration: Configuration) -> some View {
    configuration.label.font(.callout.weight(.medium)).padding(.horizontal, 15).frame(height: 29)
      .foregroundStyle(tint == nil ? Color.primary : .white)
      .background(tint ?? Color.primary.opacity(0.09), in: Capsule())
      .contentShape(Capsule()).opacity(configuration.isPressed ? 0.7 : 1)
  }
}

struct ChatControls: View {
  @ObservedObject var chat: Chat
  var defaults: UserDefaults = .standard
  var onSelection: () -> Void = {}
  @State private var target: AccessRequest?

  var body: some View {
    if chat.codex {
      let mode = chat.mode
      Button {
        if let current = ProjectMode.Target(chat) { target = AccessRequest(current) }
        else if ProjectMode.key(chat.cwd) == nil {
          chat.error = "无法确认工作目录，已使用只读模式。"
          ProjectMode.restore(chat, defaults: defaults)
        }
      } label: {
        HStack(spacing: 5) {
          Image(systemName: mode.accessIcon).font(.system(size: 13, weight: .medium))
            .foregroundStyle(mode.accessTint)
          Text(mode.accessName).font(.callout.weight(.medium))
        }.padding(.horizontal, 6).frame(height: 28).contentShape(Rectangle())
          .modifier(ControlHighlight(shape: RoundedRectangle(cornerRadius: 9),
            tint: mode == .fullAccess ? .orange : .primary, selected: target != nil))
      }.fixedSize().buttonStyle(.plain).disabled(chat.running)
        .controlHint("\(mode.accessName) · \(mode.accessDetail)")
        .accessibilityLabel("访问权限").accessibilityValue(mode.accessName)
        .accessibilityIdentifier("composer.access")
        .popover(item: $target, arrowEdge: .top) { current in
          AccessPanel(chat: chat, request: current, defaults: defaults) {
            target = nil
            onSelection()
          }
        }
        .onAppear { ProjectMode.restore(chat, defaults: defaults) }
        .onChange(of: chat.cwd) { _, _ in
          target = nil
          ProjectMode.restore(chat, defaults: defaults)
        }
        .onChange(of: chat.sessionID) { _, _ in target = nil }
        .onChange(of: chat.running) { _, running in
          target = nil
          if !running { ProjectMode.restore(chat, defaults: defaults) }
        }
        #if !LEGACY_SESSION_WRITER
          .onChange(of: chat.requiresAccountConfirmation) { _, _ in target = nil }
          .disabled(chat.requiresAccountConfirmation || chat.archiving)
        #endif
    } else {
      Image(systemName: "lock").help("终端沙盒")
    }
  }
}

// Pick a short first level without reordering either group or inventing options
// the current server doesn't support.
struct ComposerChoices<Item> {
  let primary: [Item]
  let more: [Item]

  init(_ items: [Item], id: KeyPath<Item, String>, preferred: [String]) {
    var available = Set<String>()
    let unique = items.filter {
      let key = $0[keyPath: id]
      return !key.isEmpty && available.insert(key).inserted
    }
    guard unique.count > 4 else {
      primary = unique
      more = []
      return
    }
    var quick = Set(preferred.filter(available.contains))
    for item in unique {
      guard quick.count < 3 else { break }
      quick.insert(item[keyPath: id])
    }
    primary = unique.filter { quick.contains($0[keyPath: id]) }
    more = unique.filter { !quick.contains($0[keyPath: id]) }
  }

  @MainActor @ViewBuilder
  func menu(_ moreTitle: String, @ViewBuilder rows: @escaping ([Item]) -> some View) -> some View {
    rows(primary)
    if !more.isEmpty {
      Divider()
      Menu(moreTitle) { rows(more) }
    }
  }
}

// Keep the two hit targets independent without adding another toolbar row.
private struct ComposerMenu<Items: View>: View {
  let title: String
  let label: String
  let help: String
  var gptName: String?
  @ViewBuilder let items: () -> Items

  var body: some View {
    if let gptName {
      ViewThatFits(in: .horizontal) {
        button(gptName, icon: ModelControl.blossom).fixedSize()
        button(gptName)
      }
    } else {
      button(label)
    }
  }

  private func button(_ text: String, icon: NSImage? = nil) -> some View {
    Menu {
      Section { items() } header: { Text(title) }
    } label: {
      HStack(spacing: 0) {
        if let icon { Image(nsImage: icon).accessibilityHidden(true) }
        Text(verbatim: text).padding(.leading, icon == nil ? 6 : 0)
      }.font(.system(size: 13, weight: .medium))
        .lineLimit(1).truncationMode(.middle).padding(.trailing, 6)
        .frame(minHeight: 28).contentShape(Rectangle())
    }
    .menuStyle(.borderlessButton).menuIndicator(.hidden)
    .fixedSize(horizontal: false, vertical: true)
    .modifier(ControlHighlight(shape: RoundedRectangle(cornerRadius: 9)))
    .controlHint(help)
    .accessibilityLabel(title).accessibilityValue(label)
  }
}

struct SlashPanel: View {
  typealias Item = SlashCommands.Item
  @ObservedObject var chat: Chat
  @ObservedObject var commands: SlashCommands
  let sender: ComposerSender
  @State private var hovered: Item?
  private var motion = InterfaceMotion()

  var body: some View {
    if let items = commands.items(chat) {
      let draft = chat.draft
      let active = commands.highlighted(items, draft: draft)
      VStack(spacing: 0) {
        if items.isEmpty {
          Text("没有匹配的模型").foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 38)
        } else if items.count > 5 {
          ScrollViewReader { proxy in
            ScrollView {
              rows(items, active: active, draft: draft)
            }.frame(height: 190)
              .onChange(of: active) { _, id in
                if let id { proxy.scrollTo(id) }
              }
          }
        } else {
          rows(items, active: active, draft: draft)
        }
      }
      .padding(6).frame(maxWidth: 360).fixedSize(horizontal: false, vertical: true)
      .background {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        ChromeSurface(shape)
          .background(shape.fill(Color(nsColor: .controlBackgroundColor).opacity(0.88)))
          .overlay(shape.strokeBorder(.primary.opacity(0.10), lineWidth: 0.5))
          .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
      }
      .accessibilityIdentifier("composer.commands")
      .transition(motion.reveal)
    }
  }

  private func rows(_ items: [Item], active: Item?, draft: String) -> some View {
    VStack(spacing: 0) {
      ForEach(items, id: \.self) { item in
        let detail = commands.detail(item, in: chat)
        let blocked = commands.blocked(item, in: chat) != nil
        let selected = active == item
        Button {
          guard let editor = sender.boundEditor(for: chat) else { return }
          commands.choose(item, in: chat, draft: draft, editor: editor)
          sender.resumeTyping(in: chat)
        } label: {
          HStack(spacing: 10) {
            Image(systemName: icon(item)).frame(width: 18).foregroundStyle(.secondary)
            Text(verbatim: item.title).font(.system(size: 13, weight: .medium, design: .monospaced))
            if !detail.isEmpty {
              Text(verbatim: detail).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if item == .choice(chat.selected) {
              Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
            } else if selected && !blocked {
              Image(systemName: "return").foregroundStyle(.secondary)
            }
          }
          .lineLimit(1).padding(.horizontal, 10).frame(height: 38)
          .background {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
              .fill(selected ? Color.accentColor.opacity(0.14) : .primary.opacity(hovered == item ? 0.06 : 0))
              .animation(motion.feedback, value: hovered == item)
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(blocked)
        .onHover { over in
          if over { hovered = item } else if hovered == item { hovered = nil }
        }
        .help(detail.isEmpty ? item.title : detail)
        .accessibilityAddTraits(selected ? .isSelected : [])
      }
    }
  }

  private func icon(_ item: Item) -> String {
    switch item {
    case .fast: "bolt"
    case .compact: "arrow.down.right.and.arrow.up.left"
    case .model, .choice: "cpu"
    }
  }
}

struct ModelControl: View {
  @ObservedObject var chat: Chat
  var onSelection: () -> Void = {}
  @State private var recentModels = [String]()

  static let blossom: NSImage? = {
    let asset = "OpenAI-Blossom"
    var url = Bundle.main.url(forResource: asset, withExtension: "svg")
    #if LIVE || SWIFT_PACKAGE
      // A live host can predate the bundled asset. Never search the user's cwd.
      if #filePath.hasPrefix("/") {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = root.appendingPathComponent("Assets/\(asset).svg")
        if FileManager.default.fileExists(atPath: source.path) { url = source }
      }
    #endif
    guard let url, let icon = NSImage(contentsOf: url) else { return nil }
    // AppKit sizes a native menu label from NSImage, ignoring SwiftUI's frame.
    icon.size = NSSize(width: 28, height: 28)
    icon.isTemplate = true
    return icon
  }()

  static func gptName(_ name: String) -> String? {
    guard name.hasPrefix("gpt-"), name.dropFirst(4).first?.isNumber == true else { return nil }
    let suffix = name.dropFirst(4)
    guard let split = suffix.firstIndex(of: "-") else { return String(suffix) }
    let variant = suffix[suffix.index(after: split)...]
    guard let first = variant.first else { return nil }
    return "\(suffix[..<split]) \(first.uppercased())\(variant.dropFirst())"
  }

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

  func models(recent: [String]) -> ComposerChoices<Choice> {
    ComposerChoices(chat.choices, id: \.id, preferred: [chat.selected] + recent.prefix(2))
  }

  var efforts: ComposerChoices<String> {
    ComposerChoices(chat.choice?.levels ?? [], id: \.self, preferred: [chat.effort, "medium", "high", "max"])
  }

  func modelItems(_ choices: [Choice]) -> some View {
    ForEach(choices) { choice in
      Toggle(isOn: modelBinding(choice.id)) { Text(verbatim: choice.name) }
    }
  }

  func effortItems(_ levels: [String]) -> some View {
    ForEach(levels, id: \.self) { level in
      Toggle(isOn: effortBinding(level)) { Text(verbatim: level) }
    }
  }

  var body: some View {
    let choices = models(recent: recentModels)
    let levels = efforts
    HStack(spacing: 2) {
      ComposerMenu(title: "模型", label: name, help: "切换模型 · \(name)",
        gptName: chat.codex ? Self.gptName(name) : nil) {
        choices.menu("更多模型", rows: modelItems)
      }
      .accessibilityIdentifier("composer.model")
      #if !LEGACY_FAST_MODE
        if chat.fastMode {
          Image(systemName: "bolt.fill").font(.system(size: 12, weight: .medium))
            .foregroundStyle(.orange).padding(.trailing, 3).controlHint("关闭 Fast", shortcut: "/fast")
            .accessibilityLabel("Fast 已开启")
        }
      #endif
      if chat.codex, !levels.primary.isEmpty {
        Rectangle().fill(.primary.opacity(0.15)).frame(width: 1, height: 12).accessibilityHidden(true)
        ComposerMenu(title: "推理强度", label: chat.effort.isEmpty ? "强度" : chat.effort,
          help: "调整推理强度 · \(chat.effortLabel)") {
          levels.menu("更多强度", rows: effortItems)
        }
        .accessibilityIdentifier("composer.effort")
        .layoutPriority(1)
      }
    }.disabled(!canChange)
      .onChange(of: chat.selected) { old, current in
        let last = [old] + recentModels.filter { $0 != old }
        recentModels = Array(last.filter { !$0.isEmpty && $0 != current }.prefix(2))
      }
      .onChange(of: chat.id) { _, _ in recentModels = [] }
  }
}

struct UsageStrip: View {
  @ObservedObject var chat: Chat
  @ObservedObject var meter: Meter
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
  private var sessionTotal: String {
    chat.tokenTotal.map { "\n本会话累计 " + $0.formatted() + " tokens" } ?? ""
  }
  private func limits(compact: Bool) -> some View {
    HStack(spacing: 6) {
      ForEach(meter.limits) { limit in
        let remaining = 100 - min(100, max(0, limit.used))
        HStack(spacing: 6) {
          Text("\(Self.durationLabel(limit.minutes)) 剩余")
          if !compact { segments(Double(remaining) / 100, warning: remaining < 10) }
          Text("\(remaining)%").fontWeight(.medium)
            .foregroundStyle(remaining < 10 ? Color.orange : Color.secondary)
        }
      }
    }.fixedSize()
  }
  @State private var showingContext = false

  @ViewBuilder private var contextLabel: some View {
    if let n = chat.contextUsed, let capacity = chat.contextMax,
      let percent = Self.contextPercent(used: n, capacity: capacity) {
      let fraction = Double(n) / Double(capacity)
      HStack(spacing: 6) {
        Text("上下文")
        segments(fraction, warning: fraction > 0.8)
        Text("\(percent)%").fontWeight(.medium)
          .foregroundStyle(fraction > 0.8 ? Color.orange : Color.secondary)
      }.fixedSize().controlHint("上下文已用 \(n.formatted()) / \(capacity.formatted()) tokens\(sessionTotal)")
    } else {
      Text("上下文 —").help("等待引擎返回用量\(sessionTotal)")
    }
  }

  var body: some View {
    HStack(spacing: 6) {
      #if !LEGACY_COMPACTION && !LEGACY_SESSION_WRITER
        if chat.codex && !chat.requiresAccountConfirmation {
          Button { showingContext.toggle() } label: {
            contextLabel.padding(.horizontal, 5).frame(height: 23).contentShape(Rectangle())
              .modifier(ControlHighlight(shape: RoundedRectangle(cornerRadius: 6)))
          }.buttonStyle(.plain).padding(.horizontal, -5)
            .accessibilityIdentifier("context.open")
            .accessibilityHint("查看用量构成和工具返回明细")
            .popover(isPresented: $showingContext, arrowEdge: .bottom) {
              ContextPanel(chat: chat) { showingContext = false }
            }
            .onDisappear { showingContext = false }
            .onChange(of: chat.id) { showingContext = false }
            .onChange(of: Data(chat.sessionID.utf8)) { showingContext = false }
        } else if chat.codex {
          Text("上下文 —")
        } else {
          contextLabel
        }
      #else
        contextLabel
      #endif
      Spacer(minLength: 3)
      if chat.codex {
        if let preferred = meter.limits.first(where: { $0.minutes == 10080 }) ?? meter.limits.first {
          ViewThatFits(in: .horizontal) {
            limits(compact: false)
            limits(compact: true)
            Text("\(Self.durationLabel(preferred.minutes)) 剩余 \(100 - min(100, max(0, preferred.used)))%")
          }.accessibilityElement(children: .combine).allowsHitTesting(false)
        }
      } else {
        Text("Antigravity")
      }
    }.font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
      .padding(.horizontal, 16).frame(height: 17)
  }
}
