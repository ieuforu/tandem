import SwiftUI
#if LIVE
  @testable import TandemCore
#endif

#if !LEGACY_COMPACTION && !LEGACY_SESSION_WRITER
private enum TokenLabel {
  static func amount(_ n: Int) -> String {
    guard n >= 1_000 else { return n.formatted() }
    let millions = n >= 999_950
    let size = Double(n) / (millions ? 1_000_000 : 1_000)
    return size.formatted(.number.precision(.fractionLength(0...1))) + (millions ? "M" : "K")
  }

  static func share(_ tokens: Int, of used: Int?) -> String {
    guard let used, used > 0, tokens > 0 else { return "—" }
    let ratio = Double(tokens) / Double(used)
    if ratio < 0.01 { return "<1%" }
    return ratio.formatted(.percent.precision(.fractionLength(0)))
  }
}

private extension ContextReport.Part {
  var title: String {
    switch kind {
    case .system: "系统说明"
    case .tools: "工具定义"
    case .instructions: "项目与环境"
    case .user: "用户消息"
    case .assistant: "回复与调用"
    case .output: "工具返回"
    case .summary: "压缩摘要"
    case nil: "未归类"
    }
  }

  var color: Color {
    switch kind {
    case .system: Color(red: 0.36, green: 0.71, blue: 0.33)
    case .tools: Color(red: 0.59, green: 0.49, blue: 0.92)
    case .instructions: Color(red: 0.92, green: 0.66, blue: 0.19)
    case .user: Color(red: 0.14, green: 0.66, blue: 0.56)
    case .assistant: Color(red: 0.94, green: 0.45, blue: 0.22)
    case .output: Color(red: 0.28, green: 0.55, blue: 0.93)
    case .summary: Color(red: 0.88, green: 0.32, blue: 0.57)
    case nil: Color.secondary.opacity(0.76)
    }
  }
}

private struct ContextMap: View {
  let report: ContextReport
  let threshold: Int?
  let narrow: Bool
  @State private var focus: String?
  @Environment(\.colorSchemeContrast) private var contrast

  // One column is 5% of the window. Every supported threshold falls
  // precisely in a gutter. Fractional cells preserve small categories.
  private func matrix(capacity: Int) -> some View {
    Canvas { context, size in
      let step = size.width / 20
      let gap = max(2, step * 0.20)
      let side = step - gap
      var bands: [(CGFloat, Color)] = []
      var end: CGFloat = 0
      for part in report.parts {
        end += CGFloat(part.tokens) / CGFloat(capacity) * 200
        bands.append((end, part.color.opacity(focus == nil || focus == part.id ? 1 : 0.24)))
      }
      for index in 0..<200 {
        let rect = CGRect(x: CGFloat(index / 10) * step + gap / 2,
          y: CGFloat(index % 10) * step + gap / 2, width: side, height: side)
        let tile = Path(roundedRect: rect, cornerRadius: side * 0.25)
        context.stroke(tile, with: .color(.secondary.opacity(contrast == .increased ? 0.6 : 0.26)),
          lineWidth: 0.8)
        var lo: CGFloat = 0
        for (high, color) in bands {
          let hi = min(1, high - CGFloat(index))
          if hi <= 0 { continue }
          if lo == 0 && hi == 1 {
            context.fill(tile, with: .color(color))
          } else if hi > lo {
            var layer = context
            layer.clip(to: Path(CGRect(x: rect.minX + lo * side, y: rect.minY,
              width: (hi - lo) * side, height: side)))
            layer.fill(tile, with: .color(color))
          }
          lo = hi
          if hi == 1 { break }
        }
      }
      if let threshold {
        let x = size.width * CGFloat(threshold) / 100
        var line = Path()
        line.move(to: CGPoint(x: x, y: 0))
        line.addLine(to: CGPoint(x: x, y: size.height))
        context.stroke(line, with: .color(.primary.opacity(0.76)),
          style: StrokeStyle(lineWidth: 1.25, dash: [3, 2]))
      }
    }.aspectRatio(2, contentMode: .fit).accessibilityHidden(true)
  }

  private var usage: some View {
    VStack(alignment: .leading, spacing: 9) {
      if let n = report.usage.used, let limit = report.usage.capacity,
        let percent = UsageStrip.contextPercent(used: n, capacity: limit) {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
          Text("\(percent)%").font(.system(size: 23, weight: .semibold))
          Text(verbatim: "\(n.formatted()) / \(limit.formatted())")
            .foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.75)
        }.accessibilityElement(children: .combine)
          .help("上下文还可用 \(max(0, limit - n).formatted()) tokens")
        matrix(capacity: limit)
        HStack(spacing: 5) {
          Text("每格约 \(TokenLabel.amount(max(1, limit / 200))) tokens")
          Spacer(minLength: 0)
          if let threshold {
            Text("压缩线 \(threshold)%").help("Tandem 的自动压缩阈值")
          }
        }.font(.caption).foregroundStyle(.secondary)
      } else {
        Text(report.usage.used.map { $0.formatted() + " tokens" } ?? "暂无用量")
          .font(.title3.weight(.semibold))
        Text(report.usage.used == nil ? "等待 Codex 上报用量。" : "等待 Codex 上报上下文窗口大小。").foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private var legend: some View {
    VStack(spacing: 0) {
      HStack {
        Text("构成估算").fontWeight(.medium)
        Spacer()
        Text(report.usage.used == nil ? "tokens" : "tokens     占已用")
      }.font(.callout).foregroundStyle(.secondary).padding(.bottom, 5)
      ForEach(report.parts) { part in
        HStack(spacing: 7) {
          RoundedRectangle(cornerRadius: 2.5).fill(part.color).frame(width: 10, height: 10)
          Text(part.title)
          Spacer(minLength: 2)
          Text(TokenLabel.amount(part.tokens))
          if let used = report.usage.used {
            Text(TokenLabel.share(part.tokens, of: used)).foregroundStyle(.secondary)
              .frame(width: 39, alignment: .trailing)
          }
        }.frame(height: 22).contentShape(Rectangle())
          .background { if focus == part.id { RoundedRectangle(cornerRadius: 5).fill(part.color.opacity(0.1)).padding(.horizontal, -4) } }
          .onHover { inside in
            if inside { focus = part.id } else if focus == part.id { focus = nil }
          }
          .help("\(part.title) 约 \(part.tokens.formatted()) tokens")
          .accessibilityElement(children: .combine)
      }
    }
  }

  var body: some View {
    let layout = narrow ? AnyLayout(VStackLayout(spacing: 16)) : AnyLayout(HStackLayout(spacing: 28))
    layout {
      usage.frame(maxWidth: narrow ? 300 : .infinity, alignment: .leading)
      if !report.parts.isEmpty { legend.frame(maxWidth: .infinity) }
    }
  }
}

// Use the same denominator as the legend. Bar lengths are relative to the
// largest tool. A call with no recorded text isn't evidence of a zero-cost call.
private struct ContextTools: View {
  let report: ContextReport
  let narrow: Bool
  @State private var expanded: String?
  @State private var showAll = false
  @State private var count = 8

  private func row(_ tool: ContextReport.Tool) -> some View {
    let opened = expanded == tool.id
    let ratio = Double(tool.tokens) / Double(max(report.tools.first?.tokens ?? 0, 1))
    return VStack(alignment: .leading, spacing: 0) {
      Button {
        expanded = opened ? nil : tool.id
        count = 8
      } label: {
        HStack(spacing: 8) {
          Text(verbatim: tool.name).lineLimit(1).truncationMode(.middle)
            .frame(maxWidth: narrow ? .infinity : 147, alignment: .leading)
          Text("\(tool.calls.count) 次").font(.callout).foregroundStyle(.secondary).fixedSize()
            .frame(minWidth: 38, alignment: .trailing)
          if !narrow {
            GeometryReader { geometry in
              Capsule().fill(Color.blue.opacity(0.10))
              Capsule().fill(Color.blue.opacity(0.8))
                .frame(width: tool.tokens == 0 ? 0 : max(2, geometry.size.width * ratio))
            }.frame(height: 7).padding(.horizontal, 7).accessibilityHidden(true)
          }
          Text(tool.tokens > 0 ? TokenLabel.amount(tool.tokens) : "—")
            .frame(width: 51, alignment: .trailing)
          if let used = report.usage.used {
            Text(TokenLabel.share(tool.tokens, of: used)).foregroundStyle(.secondary)
              .frame(width: 39, alignment: .trailing)
          }
          Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary).rotationEffect(.degrees(opened ? 90 : 0)).frame(width: 12)
        }.frame(height: 27).contentShape(Rectangle())
      }.buttonStyle(.plain)
        .modifier(ControlHighlight(shape: RoundedRectangle(cornerRadius: 6)))
        .accessibilityIdentifier("context.tool." + tool.name)
        .accessibilityValue(opened ? "已展开" : "已收起").help(tool.name)
      if opened {
        VStack(alignment: .leading, spacing: 6) {
          ForEach(0..<min(count, tool.calls.count), id: \.self) { i in
            HStack {
              Text("第 \(i + 1) 次")
              Spacer()
              Text(tool.calls[i] > 0 ? "约 \(tool.calls[i].formatted()) tokens" : "没有可估算的文本")
            }
          }
          if tool.calls.count > count {
            Button("再显示 \(min(20, tool.calls.count - count)) 次") { count += 20 }
              .buttonStyle(.link)
          }
        }.font(.callout).foregroundStyle(.secondary).padding(.vertical, 6)
          .padding(.leading, 12).padding(.trailing, 20)
          .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 2) }
          .padding(.leading, 5)
      }
    }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 3) {
      HStack {
        Text("工具返回").font(.headline)
        Spacer()
        Text("估算 tokens" + (report.usage.used == nil ? "" : " · 占已用"))
          .font(.caption).foregroundStyle(.secondary)
      }.padding(.bottom, 3)
      if report.tools.isEmpty {
        Text("当前记录中没有可展开的工具调用。").font(.callout).foregroundStyle(.secondary)
      }
      LazyVStack(spacing: 3) {
        ForEach(report.tools.prefix(showAll ? report.tools.count : 4)) { row($0) }
      }
      if report.tools.count > 4 {
        Button(showAll ? "收起" : "另有 \(report.tools.count - 4) 种工具") { showAll.toggle() }
          .buttonStyle(.link).font(.callout)
      }
    }
  }
}

private struct ContextContent: View {
  let report: ContextReport
  let threshold: Int?
  let narrow: Bool

  private func metric(_ title: String, _ count: Int?) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title).font(.callout).foregroundStyle(.secondary)
      Text(verbatim: count?.formatted() ?? "—").font(.system(size: 14, weight: .medium))
        .lineLimit(1).minimumScaleFactor(0.75)
    }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
  }

  private var note: String {
    var parts = [String]()
    if report.compacted { parts.append("已排除压缩前的旧记录") }
    parts.append(report.partial ? "仅按部分记录估算" : "分类按可见文本估算")
    if report.scaled { parts.append("已按总量等比缩放") }
    else if report.parts.contains(where: { $0.kind == nil }) { parts.append("未归类包含图片等无法拆分的用量") }
    return parts.joined(separator: "，") + "。"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      ContextMap(report: report, threshold: threshold, narrow: narrow)
      let u = report.usage
      if u.input != nil || u.output != nil || u.cached != nil || u.reasoning != nil {
        Divider()
        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: narrow ? 2 : 4),
          alignment: .leading, spacing: 12) {
          metric("最近输入", u.input)
          metric("其中缓存", u.cached)
          metric("最近输出", u.output)
          metric("其中推理", u.reasoning)
        }
      }
      if !report.parts.isEmpty || !report.tools.isEmpty {
        Divider()
        ContextTools(report: report, narrow: narrow)
        Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
    }.padding(.horizontal, 20).padding(.vertical, 15)
  }
}

struct ContextPanel: View {
  @ObservedObject var chat: Chat
  let close: () -> Void
  @AppStorage(CompactionPolicy.key) private var setting = CompactionPolicy.standard
  @State private var report: ContextReport?
  @State private var confirming = false
  @State private var checking = false
  @State private var failure: String?
  @State private var refresh = 0
  @State private var loading = true
  @State private var measured: CGFloat = 480
  private var glass = GlassMode()

  private var threshold: Int? { CompactionPolicy.thresholds.contains(setting) ? setting : nil }

  private var model: String {
    let name = chat.choice?.name ?? chat.selected
    if name.isEmpty { return "Codex" }
    return ModelControl.gptName(name) ?? name
  }

  private var header: some View {
    HStack(spacing: 8) {
      Text("上下文").font(.system(size: 15, weight: .semibold)).fixedSize()
      Text(verbatim: chat.title).foregroundStyle(.secondary).truncationMode(.middle)
        .lineLimit(1).help(chat.title)
      Spacer(minLength: 2)
      if let icon = ModelControl.blossom {
        Image(nsImage: icon).resizable().frame(width: 26, height: 26).padding(.horizontal, -5).accessibilityHidden(true)
      }
      Text(verbatim: model).lineLimit(1).truncationMode(.middle).layoutPriority(1)
      #if !LEGACY_FAST_MODE
        if chat.fastMode {
          Image(systemName: "bolt.fill").foregroundStyle(.orange).help("Fast 已开启")
            .accessibilityLabel("Fast 已开启")
        }
      #endif
      if !chat.effort.isEmpty {
        Text(verbatim: chat.effort).foregroundStyle(.secondary).lineLimit(1).layoutPriority(1)
      }
      Button { refresh += 1 } label: {
        Image(systemName: "arrow.clockwise").frame(width: 24, height: 24).contentShape(Circle())
      }.buttonStyle(.plain).disabled(loading).modifier(ControlHighlight(shape: Circle()))
        .accessibilityLabel("刷新用量").help("刷新用量")
      Button(action: close) {
        Image(systemName: "xmark").frame(width: 24, height: 24).contentShape(Circle())
      }.buttonStyle(.plain).modifier(ControlHighlight(shape: Circle()))
        .accessibilityLabel("关闭").help("关闭")
    }.padding(.leading, 20).padding(.trailing, 12).frame(height: 47)
  }

  private var distance: String {
    guard let threshold else { return "跟随 Codex 自动压缩" }
    var title = "自动压缩 \(threshold)%"
    if let remaining = ContextReport.Usage.snapshot(chat).untilThreshold(threshold) {
      title += remaining == 0 ? " · 已达阈值" : " · 距阈值还有 \(TokenLabel.amount(remaining)) tokens"
    }
    return title
  }

  private func compact() {
    guard confirming, !checking, ContextCompaction.manualBlock(chat) == nil else { return }
    confirming = false
    checking = true
    let id = chat.sessionID
    Task {
      defer { checking = false }
      guard chat.sessionID.utf8.elementsEqual(id.utf8) else { return }
      failure = await ContextCompaction.fromPanel(chat)
      if failure == nil { close() }
    }
  }

  private var footer: some View {
    VStack(alignment: .leading, spacing: 5) {
      if let failure {
        Text(failure).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
      }
      HStack(spacing: 8) {
        if confirming {
          Text("压缩会消耗额度，当前草稿会保留。").fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 2)
          Button("取消") { confirming = false }.buttonStyle(.bordered)
          Button("确认压缩", action: compact).buttonStyle(.borderedProminent)
            .disabled(ContextCompaction.manualBlock(chat) != nil)
        } else {
          let block = ContextCompaction.manualBlock(chat)
          Text(distance).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .help("Tandem 发起的任务结束且会话空闲时才会提前压缩。可在设置中更改阈值。")
          Spacer(minLength: 2)
          if checking { ProgressView().controlSize(.small) }
          Button("立即压缩…") { failure = nil; confirming = true }
            .buttonStyle(.bordered).disabled(checking || block != nil)
            .help(block ?? "压缩当前上下文，保留草稿")
            .accessibilityHint(block ?? "确认后发起压缩")
            .accessibilityIdentifier("context.compact")
        }
      }
    }.font(.callout).padding(.horizontal, 18).padding(.vertical, 12)
  }

  // Scans are tied to the popover. Coalesce successive reports during
  // streaming, and never rescan for individual text deltas or keystrokes.
  private struct Query: Equatable {
    let usage: ContextReport.Usage
    let refresh: Int
    let running: Bool
    let path: Data
    let session: Data
    let account: Int?

    @MainActor init(_ chat: Chat, refresh: Int) {
      usage = .snapshot(chat)
      self.refresh = refresh
      running = chat.running
      session = Data(chat.sessionID.utf8)
      account = chat.meter?.account
      #if LEGACY_CONTEXT_DETAILS
        path = Data()
      #else
        path = Data(chat.contextLogPath.utf8)
      #endif
    }
  }

  var body: some View {
    let screen = chat.workspace?.workspaceWindow?.screen ?? NSScreen.main
    let width = min(628, (screen?.visibleFrame.width ?? 750) - 44)
    let height = min(608, (screen?.visibleFrame.height ?? 790) - 100)
    let query = Query(chat, refresh: refresh)
    VStack(spacing: 0) {
      header
      Divider()
      if chat.requiresAccountConfirmation {
        Text("请先确认当前账号").frame(maxWidth: .infinity, minHeight: 110)
      } else if let report {
        ScrollView {
          ContextContent(report: report, threshold: threshold, narrow: width < 545)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measured = ceil($0) }
        }.scrollBounceBehavior(.basedOnSize)
          .frame(idealHeight: measured, maxHeight: measured)
      } else {
        Group {
          if loading { ProgressView().controlSize(.small) }
          else { Text("暂时无法读取会话用量").foregroundStyle(.secondary) }
        }.frame(maxWidth: .infinity, minHeight: 110)
      }
      Divider()
      footer.fixedSize(horizontal: false, vertical: true)
    }.frame(width: width).frame(maxHeight: height).fixedSize(horizontal: true, vertical: true)
      .foregroundStyle(.primary).font(.body).monospacedDigit().lineLimit(nil)
      .background {
        if glass.needsSolidBackground { Color(nsColor: .windowBackgroundColor) }
        else if !glass.active { Color(nsColor: .windowBackgroundColor).opacity(0.78) }
      }
      .onExitCommand { if confirming { confirming = false } else { close() } }
      .onChange(of: chat.running) { confirming = false; failure = nil }
      .onChange(of: chat.requiresAccountConfirmation) { report = nil; close() }
      .onChange(of: query.session) { report = nil; close() }
      .onChange(of: query.account) { report = nil; close() }
      .onChange(of: query.path) { report = nil }
      .task(id: query) {
        if report != nil && query.running && !loading {
          do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
        }
        loading = true
        let value = await ContextReport.read(chat)
        guard !Task.isCancelled else { return }
        loading = false
        report = value
      }
  }
}
#endif
