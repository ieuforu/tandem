import AppKit
import Combine
import SwiftUI

#if LIVE
  @testable import TandemCore
#endif

extension ReplyState {
  var badge: (String, String, Color) {
    switch self {
    case .idle: return ("", "circle", .secondary)
    case .working: return ("正在回复…", "waveform", .accentColor)
    case .question: return ("等待你回答", "questionmark.bubble", .accentColor)
    case .approval: return ("等待你的确认", "hand.raised.fill", .orange)
    case .stopping: return ("正在停止…", "stop.circle", .secondary)
    case .done: return ("已完成", "checkmark", .secondary)
    case .stopped: return ("已停止", "stop.circle.fill", .secondary)
    case .failed: return ("回复失败", "exclamationmark.circle.fill", .red)
    case .unknown: return ("结果待确认", "questionmark.circle", .orange)
    }
  }
}
struct WaitingDots: View {
  var body: some View {
    Layers().frame(width: 21, height: 5)
      .allowsHitTesting(false).accessibilityHidden(true)
  }

  private struct Layers: NSViewRepresentable {
    @Environment(\.accessibilityReduceMotion) private var reduce

    func makeNSView(context: Context) -> PulseView { PulseView() }
    func updateNSView(_ view: PulseView, context: Context) {
      view.apply(color: Color.secondary.resolve(in: context.environment).cgColor, reduceMotion: reduce)
    }
  }

  final class PulseView: NSView {
    private let dots = (0..<3).map { _ in CALayer() }
    private var changes: AnyCancellable?
    private var reduceMotion = false
    private var animating = false

    init() {
      super.init(frame: .zero)
      wantsLayer = true
      for (index, dot) in dots.enumerated() {
        dot.bounds = CGRect(x: 0, y: 0, width: 5, height: 5)
        dot.position = CGPoint(x: 2.5 + CGFloat(index) * 8, y: 2.5)
        dot.cornerRadius = 2.5
        // The model layer holds the same resting appearance as Reduce Motion.
        dot.opacity = 0.7725
        dot.transform = CATransform3DMakeScale(0.93, 0.93, 1)
        layer?.addSublayer(dot)
      }
      let center = NotificationCenter.default
      changes = center.publisher(for: NSWindow.didChangeOcclusionStateNotification)
        .merge(with: center.publisher(for: .NSProcessInfoPowerStateDidChange))
        .receive(on: DispatchQueue.main)
        .sink { [weak self] note in
          if note.name == .NSProcessInfoPowerStateDidChange || note.object as? NSWindow === self?.window {
            self?.updateAnimation()
          }
        }
    }

    required init?(coder: NSCoder) { nil }

    func apply(color: CGColor, reduceMotion: Bool) {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      for dot in dots where dot.backgroundColor != color { dot.backgroundColor = color }
      CATransaction.commit()
      self.reduceMotion = reduceMotion
      updateAnimation()
    }

    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      updateAnimation()
    }
    override func viewDidHide() {
      super.viewDidHide()
      updateAnimation()
    }
    override func viewDidUnhide() {
      super.viewDidUnhide()
      updateAnimation()
    }

    private func updateAnimation() {
      let shouldAnimate = !reduceMotion && !isHiddenOrHasHiddenAncestor
        && window?.occlusionState.contains(.visible) == true && !ProcessInfo.processInfo.isLowPowerModeEnabled
      guard shouldAnimate != animating else { return }
      animating = shouldAnimate
      // Core Animation interpolates the same sine wave without a SwiftUI tick.
      let period = 2 * Double.pi
      for (index, dot) in dots.enumerated() {
        guard shouldAnimate else {
          dot.removeAnimation(forKey: "pulse")
          continue
        }
        let pulses = (0...24).map { 0.5 + 0.5 * sin(period * Double($0) / 24 - Double(index) * 0.95) }
        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = pulses.map { 0.35 + $0 * 0.65 }
        opacity.duration = period / 5.4
        let scale = CAKeyframeAnimation(keyPath: "transform.scale")
        scale.values = pulses.map { 0.8 + $0 * 0.2 }
        scale.duration = opacity.duration
        let pulse = CAAnimationGroup()
        pulse.animations = [opacity, scale]
        pulse.duration = opacity.duration
        pulse.repeatCount = .infinity
        dot.add(pulse, forKey: "pulse")
      }
    }
  }
}
struct ReplyBadge: View {
  let state: ReplyState
  var body: some View {
    let (title, icon, color) = state.badge
    HStack(spacing: 5) {
      if state == .working {
        WaitingDots()
      } else if state == .stopping {
        ProgressView().controlSize(.mini)
      } else {
        Image(systemName: icon).foregroundStyle(color)
      }
      Text(title).foregroundStyle(.secondary)
    }.font(.callout.weight(.medium)).fixedSize().accessibilityElement(children: .combine)
  }
}

#if LEGACY_SUPPLEMENT
// Hot-reloaded UI can still be hosted by a core predating tracked supplements.
extension Chat {
  var hasDraft: Bool { !draft.isEmpty || !photos.isEmpty }
  var canSupplement: Bool {
    codex && running && !stopping && !ended && ready && !Timeline.memory(id).steering && !activeTurn.isEmpty
      && !sessionID.isEmpty && photos.isEmpty && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  func supplement() {
    let memory = Timeline.memory(id)
    guard canSupplement, !memory.steering else { return }
    let turn = activeTurn, thread = sessionID, source = rpc, text = draft
    memory.steering = true
    draft = ""
    Task {
      defer { memory.steering = false; objectWillChange.send() }
      do {
        guard running, !stopping, turn == activeTurn, thread == sessionID, rpc === source
        else { throw Issue("本轮已结束") }
        let response = try await source.call("turn/steer", [
          "threadId": thread, "expectedTurnId": turn, "input": payload(text, []),
        ], timeout: 15)
        guard response.str("turnId") == turn else { throw Issue("回合不匹配") }
      } catch {
        guard !ended else { return }
        draft = [text, draft].filter { !$0.isEmpty }.joined(separator: "\n")
        self.error = "未能确认补充消息，已保留草稿。 " + error.localizedDescription
      }
    }
  }
}
#endif

// A cached page or a replaced card can still deliver one final action
// before the next layout pass. Only the visible request can take input.
extension Chat {
  func presentsRequest(_ request: Consent) -> Bool {
    acceptsComposerInput && running && !stopping && requests.first?.id == request.id
  }
}

#if !LEGACY_QUESTIONS
private struct QuestionCard: View {
  let chat: Chat
  let request: Consent
  @ObservedObject var form: QuestionForm

  private func text(for id: String) -> Binding<String> {
    Binding {
      if case .text(let value) = form.answers[id] { return value }
      return ""
    } set: { value in
      guard chat.presentsRequest(request) else { return }
      // A field editor can echo the programmatic clear after an option tap.
      if value.isEmpty, case .option = form.answers[id] { return }
      form.answers[id] = .text(value)
    }
  }

  @ViewBuilder private func editor(_ question: QuestionForm.Question) -> some View {
    if !question.header.isEmpty {
      Text(verbatim: question.header).font(.caption.bold()).foregroundStyle(.secondary)
    }
    Text(verbatim: question.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
    ForEach(question.options) { option in
      let selected = form.answers[question.id] == .option(option.id)
      Button {
        guard chat.presentsRequest(request) else { return }
        form.answers[question.id] = .option(option.id)
      } label: {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
          Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
          VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: option.id).fontWeight(.medium)
            if !option.detail.isEmpty {
              Text(verbatim: option.detail).font(.callout).foregroundStyle(.secondary)
            }
          }.fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
      }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
    if question.acceptsText {
      if question.secret {
        SecureField("输入回答", text: text(for: question.id))
          .accessibilityLabel(question.text)
          .accessibilityHint("提交后，Codex 可能将回答保存在本机会话记录中。")
      } else {
        TextField(question.options.isEmpty ? "输入回答" : "其他回答",
          text: text(for: question.id), axis: .vertical)
          .lineLimit(1...4).accessibilityLabel(question.text)
      }
    }
  }

  var body: some View {
    #if LEGACY_QUESTION_PROGRESS
      let incomplete = form.result == nil
    #else
      let remaining = form.unanswered
      let incomplete = !form.active || !remaining.isEmpty
    #endif
    ScrollViewReader { proxy in
      VStack(alignment: .leading, spacing: 8) {
        HStack {
          Label(form.blocking ? "等待你回答" : "Codex 提问，请回答或跳过", systemImage: "questionmark.bubble")
            .font(.headline)
          #if !LEGACY_QUESTION_PROGRESS
            if form.questions.count > 1 {
              Spacer()
              Text("已答 \(form.questions.count - remaining.count)/\(form.questions.count)")
                .font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
          #endif
        }
        ScrollView {
          VStack(alignment: .leading, spacing: 8) {
            ForEach(form.questions) { question in
              if question.id != form.questions.first?.id { Divider() }
              VStack(alignment: .leading, spacing: 8) {
                editor(question)
              }.id(question.id)
            }
          }.frame(maxWidth: .infinity, alignment: .leading)
        }.hoverScroll().frame(maxHeight: 170)
        if form.questions.contains(where: { $0.secret && $0.acceptsText }) {
          Label("提交后，Codex 会收到回答，并可能将它保存在本机会话记录中。", systemImage: "lock")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        HStack {
          #if !LEGACY_QUESTION_PROGRESS
            if form.questions.count > 1, let question = remaining.first {
              Button("定位未答题") { proxy.scrollTo(question.id, anchor: .top) }
                .buttonStyle(.link).help("跳到第一个未回答的问题")
            }
          #endif
          Spacer()
          Button("跳过") {
            if chat.presentsRequest(request) { chat.respond(request, allow: false) }
          }.help(form.questions.count > 1 ? "跳过这组问题，不提交任何回答" : "跳过这个问题")
          Button("提交回答") {
            if chat.presentsRequest(request) { chat.answer(request) }
          }.buttonStyle(.borderedProminent).disabled(incomplete)
        }
      }.padding(12).background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
    }
  }
}
#endif

// Keep the same NSTextView (including IME and undo state) across line wraps.
// Measure against the compact width first so moving the controls never causes
// a draft to alternate between the two layouts.
private struct ComposerLayout: Layout {
  let hasLineBreak: Bool

  private func frames(width: CGFloat, views: Subviews) -> (add: CGRect, editor: CGRect, actions: CGRect) {
    let add = views[0].sizeThatFits(.unspecified)
    var actions = views[2].sizeThatFits(.unspecified)
    actions.width = min(actions.width, max(0, width - add.width - 8))
    let row = max(add.height, actions.height)
    let leading = add.width + 6
    let inline = width - leading - 8 - actions.width
    if !hasLineBreak, inline >= 240 {
      let editor = views[1].sizeThatFits(.init(width: inline, height: nil))
      if editor.height <= row {
        return (CGRect(x: 0, y: (row - add.height) / 2, width: add.width, height: add.height),
          CGRect(x: leading, y: (row - editor.height) / 2, width: inline, height: editor.height),
          CGRect(x: width - actions.width, y: (row - actions.height) / 2, width: actions.width, height: actions.height))
      }
    }
    let editor = views[1].sizeThatFits(.init(width: width, height: nil))
    let y = editor.height + 10
    return (CGRect(x: 0, y: y + (row - add.height) / 2, width: add.width, height: add.height),
      CGRect(x: 0, y: 5, width: width, height: editor.height),
      CGRect(x: width - actions.width, y: y + (row - actions.height) / 2, width: actions.width, height: actions.height))
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.width ?? 800
    let items = frames(width: width, views: subviews)
    return CGSize(width: width, height: max(items.add.maxY, items.actions.maxY))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let items = frames(width: bounds.width, views: subviews)
    for (view, frame) in zip(subviews, [items.add, items.editor, items.actions]) {
      view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.midY),
        anchor: .leading, proposal: ProposedViewSize(frame.size))
    }
  }
}

struct ComposerActionStyle: ButtonStyle {
  private var motion = InterfaceMotion()

  func makeBody(configuration: Configuration) -> some View {
    let pressed = configuration.isPressed
    configuration.label.animation(pressed ? motion.press : motion.feedback) {
      $0.opacity(pressed ? 0.82 : 1)
        .scaleEffect(pressed && !motion.reduced ? 0.92 : 1)
    }
    .modifier(ControlHighlight(shape: Circle()))
  }
}

// Keep the editor's proposed width and the hit target stable across symbols.
private struct ComposerActionIcon: View {
  let name: String
  var body: some View {
    Image(systemName: name).font(.system(size: 27))
      .frame(width: 30, height: 30).contentShape(Circle())
  }
}

// Arrow-key navigation only invalidates this button and the command panel.
private struct CommandButton: View {
  @ObservedObject var chat: Chat
  @ObservedObject var commands: SlashCommands
  let sender: ComposerSender
  private var motion = InterfaceMotion()

  var body: some View {
    let draft = chat.draft
    let items = commands.items(chat)
    let selected = items.flatMap { commands.highlighted($0, draft: draft) }
    let blocked = selected.flatMap { commands.blocked($0, in: chat) }
    let enabled = chat.canSend && (items == nil || (selected != nil && blocked == nil))
    let title = if let selected { "执行 \(selected.title)" }
      else if let items { items.isEmpty ? "没有匹配的模型" : "用 ↑↓ 选择命令" }
      else { "重新打开命令列表" }
    Button {
      guard !chat.running, chat.codex, SlashCommands.matches(draft),
        SourceText.identical(chat.draft, draft) else { return }
      sender.submit(chat)
    } label: {
      ComposerActionIcon(name: "command.circle.fill")
    }.buttonStyle(ComposerActionStyle()).foregroundStyle(
      enabled ? Color.accentColor : Color.secondary.opacity(0.5)
    ).disabled(!enabled)
      .animation(motion.feedback, value: enabled)
      .help(blocked ?? title)
      .accessibilityLabel(title)
      .accessibilityHint(blocked ?? "")
  }
}

#if !LEGACY_MESSAGE_QUEUE
private struct QueuedMessages: View {
  @ObservedObject var chat: Chat
  let sender: ComposerSender

  var body: some View {
    if !chat.queuedMessages.isEmpty {
      VStack(alignment: .leading, spacing: 2) {
        if chat.queuePaused {
          Label("排队已暂停，点编辑移回草稿", systemImage: "pause.circle")
            .font(.callout).foregroundStyle(.orange)
        } else if chat.rpc.shared {
          Text(chat.running ? "手机接力中，本轮结束后请手动发送" : "手机接力中，等待你确认发送")
            .font(.callout).foregroundStyle(.secondary)
        }
        ForEach(chat.queuedMessages) { message in
          HStack(spacing: 8) {
            Image(systemName: "clock").foregroundStyle(.secondary).accessibilityLabel("待发送")
            Text(verbatim: String(message.text.prefix(160)))
              .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            if chat.rpc.shared && !chat.running && !chat.queuePaused && chat.queuedMessages.first?.id == message.id {
              if chat.checkingQueue {
                ProgressView().controlSize(.small)
              } else {
                Button("发送") { Task { await chat.confirmQueued(message.id) } }
                  .buttonStyle(.borderless).disabled(!chat.canConfirmQueued)
                  .foregroundStyle(Color.accentColor)
                  .help("确认共享会话空闲后发送这一条").accessibilityLabel("发送排队消息")
              }
            }
            Button { sender.editQueued(message.id, in: chat) } label: {
              Image(systemName: "pencil").frame(width: 24, height: 24).contentShape(Rectangle())
            }.help("移回输入框编辑，保留已有草稿").accessibilityLabel("编辑排队消息")
            Button {
              if chat.acceptsComposerInput { chat.withdrawQueued(message.id) }
            } label: {
              Image(systemName: "xmark").frame(width: 24, height: 24).contentShape(Rectangle())
            }.help("撤回并删除这条排队消息").accessibilityLabel("撤回排队消息")
          }
        }
      }.buttonStyle(.plain).font(.callout).padding(.horizontal, 11).padding(.vertical, 2)
        .modifier(ComposerHint())
    }
  }
}

private struct RunningActions: View {
  @ObservedObject var chat: Chat
  let sender: ComposerSender
  let commandReturn: Bool
  private var motion = InterfaceMotion()
  private var queueHelp: String {
    if chat.queuePaused { return "请先处理已暂停的消息" }
    if chat.queuedMessages.count >= Chat.queueLimit { return "最多排队 \(Chat.queueLimit) 条" }
    if !chat.photos.isEmpty { return "只支持排队文字消息" }
    if chat.awaitingSupplement { return "请等待补充消息确认" }
    if chat.rpc.shared { return "手机接力模式下只排队，本轮结束后请手动确认发送" }
    return "本轮成功后按顺序发送，切换会话或停止会暂停排队"
  }
  var body: some View {
    let turn = chat.activeTurn
    let queueTitle = chat.rpc.shared ? "本轮后确认发送" : "本轮结束后发送"
    let canSupplement = chat.canSupplement
    let canQueue = chat.canQueue
    HStack(spacing: 16) {
      Spacer(minLength: 0)
      Button {
        guard chat.running, chat.activeTurn == turn else { return }
        sender.submit(chat)
      } label: {
        HStack(spacing: 4) {
          Text("补充当前任务")
          Text(commandReturn ? "⌘↩" : "↩").foregroundStyle(.secondary)
        }.foregroundStyle(canSupplement ? Color.accentColor : Color.secondary)
          .animation(motion.feedback, value: canSupplement)
      }.disabled(!canSupplement).help("补充到当前任务，不中断生成")
        .accessibilityLabel("补充当前任务")
      Button {
        sender.enqueue(chat, after: turn)
      } label: {
        Label(queueTitle, systemImage: "clock")
          .foregroundStyle(canQueue ? Color.accentColor : Color.secondary)
          .animation(motion.feedback, value: canQueue)
      }.disabled(!canQueue).help(queueHelp).accessibilityLabel(queueTitle)
    }.buttonStyle(.borderless).font(.callout.weight(.medium)).lineLimit(1)
      .padding(.horizontal, 6).padding(.bottom, 2)
  }
}
#endif

private struct ComposerSurface: View {
  let sender: ComposerSender
  private var motion = InterfaceMotion()
  @State private var pulse = 0

  var body: some View {
    // Anchor the animated glass to the bottom. The editor, selection and
    // transcript inset get their final geometry in a single layout pass.
    GeometryReader { proxy in
      Color.clear.overlay(alignment: .bottom) {
        ChromeSurface(RoundedRectangle(cornerRadius: 22, style: .continuous))
          .frame(height: proxy.size.height)
          .animation(motion.movement, value: proxy.size.height)
      }
    }
    .keyframeAnimator(initialValue: CGFloat.zero, trigger: pulse) { surface, amount in
      surface.scaleEffect(x: 1 + amount * 0.006, y: 1 + amount * 0.035)
    } keyframes: { _ in
      CubicKeyframe(1, duration: 0.09)
      SpringKeyframe(0, duration: 0.28, spring: .snappy)
    }
    .onReceive(sender.presses) { if !motion.reduced { pulse &+= 1 } }
    .allowsHitTesting(false)
  }
}

private struct ListSyncTimeKey: EnvironmentKey {
  static let defaultValue: Date? = nil
}
extension EnvironmentValues {
  var tandemListSync: Date? {
    get { self[ListSyncTimeKey.self] }
    set { self[ListSyncTimeKey.self] = newValue }
  }
}

// Read just the end of the loaded transcript on demand. No second model
// request, draft mutation, disk cache, or work in the streaming update path.
struct ConversationRecap {
  var question = ""
  var answer = ""
  var commands = 0
  var failed = 0
  var edits = 0
  var clipped = false

  static func excerpt(_ source: String, limit: Int) -> String {
    let bytes = source.utf8.prefix(limit * 4)
    let text = String(String(decoding: bytes, as: UTF8.self).prefix(limit))
    let clipped = text.utf8.count < source.utf8.count
    let clean = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return clean.isEmpty ? "" : clean + (clipped ? "…" : "")
  }

  init(_ lines: [Line], currentTurn: String? = nil) {
    var turn = currentTurn.map { $0[...] }
    var metadata = Line.BrowserCompletion()
    for row in lines.suffix(512).reversed() {
      if row.label == "contextCompaction" { continue }
      if row.kind == .agent, metadata.title(of: row) != nil { continue }
      if let turn, let other = row.activityTurn, !turn.utf8.elementsEqual(other.utf8) { return }
      if turn == nil { turn = row.activityTurn }
      switch row.kind {
      case .user:
        question = Self.excerpt(row.text, limit: 140)
        if question.isEmpty && !row.photos.isEmpty { question = "图片 × \(row.photos.count)" }
        return
      case .agent:
        if answer.isEmpty { answer = Self.excerpt(row.text, limit: 320) }
      case .tool:
        if row.activity?.kind == .shell { commands += 1 }
        if row.activity?.kind == .edit { edits += 1 }
        if row.activity?.state == .failed { failed += 1 }
      }
    }
    clipped = lines.count > 512
  }

  @MainActor static func current(_ chat: Chat) -> Self {
    #if !LEGACY_PROMPT
      if chat.running && chat.codex {
        if let user = chat.pendingUser, chat.activeTurn.isEmpty {
          return Self([user])
        }
        if !chat.activeTurn.isEmpty {
          var excerpt = Self(chat.lines, currentTurn: chat.activeTurn)
          if excerpt.question.isEmpty, let user = chat.pendingUser {
            excerpt.question = Self([user]).question
          }
          return excerpt
        }
      }
    #endif
    return Self(chat.lines)
  }
}

private struct RecapPanel: View {
  @ObservedObject var chat: Chat
  let latest: () -> Void
  @State private var snapshot: ConversationRecap?
  @Environment(\.tandemListSync) private var synced
  @Environment(\.dismiss) private var dismiss

  @ViewBuilder private func section(_ heading: String, _ value: String, lines: Int) -> some View {
    if !value.isEmpty {
      VStack(alignment: .leading, spacing: 4) {
        Text(verbatim: heading).font(.caption.weight(.medium)).foregroundStyle(.secondary)
        Text(verbatim: value).lineLimit(lines).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
          .textSelection(.enabled)
      }
    }
  }

  private var connection: String {
    #if !LEGACY_RUNTIME
      if let label = chat.link.label { return label }
    #endif
    #if !LIVE || !LEGACY_CWD || LIVE_SHARED_CWD
      if chat.rpc.shared {
        return chat.rpc.connected && chat.ready ? "已连接共享服务" : "共享服务未连接"
      }
      if SharedCodexHost.enabled { return "共享服务未连接" }
    #endif
    return chat.rpc.connected ? "独立连接" : "未连接"
  }

  @ViewBuilder private var details: some View {
    let recap = snapshot ?? ConversationRecap.current(chat)
    let state = ReplyState.current(chat)
    HStack {
      Text("会话回顾").font(.headline)
      Spacer()
      if state != .idle { ReplyBadge(state: state) }
    }
    if chat.codex {
      HStack(spacing: 5) {
        Image(systemName: "desktopcomputer")
        Text(verbatim: connection)
        Spacer()
        if let synced {
          Text("列表同步 \(synced.formatted(ReplyFooter.clock))")
            .monospacedDigit().help(synced.formatted(date: .long, time: .standard))
        }
      }.font(.caption).foregroundStyle(.secondary)
        .help("此处显示本机与 Codex 服务的连接状态，无法判断 iPhone 是否在线。")
    }
    if !recap.question.isEmpty || !recap.answer.isEmpty {
      Divider()
      section("最近提问", recap.question, lines: 3)
      section("最近回复", recap.answer, lines: 6)
    }
    #if !LEGACY_TURN_PLAN
      if let plan = chat.turnPlan, let step = plan.steps.first(where: { $0.status == .inProgress })
        ?? plan.steps.first(where: { $0.status == .pending }) {
        section("任务计划 · \(plan.completed)/\(plan.steps.count)", step.text, lines: 2)
      }
    #endif
    if recap.commands + recap.edits + recap.failed > 0 {
      HStack(spacing: 12) {
        if recap.commands > 0 { Label("\(recap.commands) 条命令", systemImage: "terminal") }
        if recap.edits > 0 { Label("\(recap.edits) 次编辑", systemImage: "pencil") }
        if recap.failed > 0 { Text("\(recap.failed) 次失败").foregroundStyle(.orange) }
      }.foregroundStyle(.secondary).font(.callout)
    }
    Divider()
    HStack {
      Text(recap.clipped ? "最近 512 条记录的摘录" : "本机摘录").font(.caption).foregroundStyle(.secondary)
      Spacer()
      Button("回到最新消息") { dismiss(); latest() }
        .accessibilityIdentifier("recap.latest")
    }
  }
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      #if !LEGACY_SESSION_WRITER
        if chat.requiresAccountConfirmation { Text("请先确认会话所属账号。") }
        else { details }
      #else
        details
      #endif
    }.padding(18).frame(width: 352, alignment: .leading)
      #if !LEGACY_TRANSCRIPT && !LEGACY_COMMAND_OUTPUT
        // Only the presented popover observes transcript activity. Do not
        // hold the backing array or rescan it for every text fragment.
        .onReceive(chat.transcript.$value.merge(with: chat.commandOutput.$value)
          .throttle(for: .milliseconds(400), scheduler: RunLoop.main, latest: true)) { _ in
            snapshot = ConversationRecap.current(chat)
          }
        .onChange(of: chat.running) { _, _ in snapshot = nil }
      #endif
  }
}

struct Conversation: View {
  @ObservedObject private var reading = ReadingPreferences.shared
  static let findSpace: CGFloat = 88
  #if LEGACY_INSPECTOR
    @State private var legacyInspector: InspectorTab?
    private var panel: Binding<InspectorTab?> { $legacyInspector }
  #else
    private var panel: Binding<InspectorTab?> { $chat.inspector }
  #endif
  @State private var available: CGFloat = 0
  private var inspectorWidth: CGFloat { min(490, max(340, available * 0.37)) }
  @ObservedObject var chat: Chat
  let collapsed: Bool
  let meter: Meter
  var sidebarWidth: CGFloat = 0
  var finding = false
  var notices: ReplyNotices? = nil
  @AppStorage("Tandem.commandReturn") private var commandReturn = false
  private func addImage() {
    guard chat.acceptsComposerInput else { return }
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.image]
    panel.allowsMultipleSelection = true
    defer { sender.resumeTyping(in: chat) }
    guard panel.runModal() == .OK, chat.acceptsComposerInput else { return }
    ComposerImages.files(panel.urls).add(to: chat, via: sender.boundEditor(for: chat))
  }
  @State var follow = true
  @State private var returnControl = ReturnControl()
  @State private var sender = ComposerSender()
  private var motion = InterfaceMotion()
  @State private var outgoing: Outgoing?
  @State private var arrivingIndex: Int?
  private func sendMessage() {
    guard chat.acceptsComposerInput else { return }
    if chat.running {
      chat.supplement()
      return
    }
    guard chat.canSend else { return }
    let index = chat.lines.lazy.filter { $0.kind == .user }.count
    #if LEGACY_PROMPT
      let row = Line(kind: .user, text: chat.draft.trimmingCharacters(in: .whitespacesAndNewlines),
        photos: chat.photos)
    #endif
    ProjectMode.submit(chat)
    guard chat.running else { return }
    #if !LEGACY_PROMPT
      // Share the real local identity until the server assigns an item ID.
      guard let row = chat.pendingUser else { return }
    #endif
    let preview = Outgoing(index: index, row: row)
    follow = true
    jump &+= 1
    outgoing = preview
    arrivingIndex = preview.index
  }
  @State private var jump = 0
  #if LEGACY_CORE
    @State private var legacyResult: ReplyState = .idle
    @State private var seenRunning = false
    private func legacyStatus() async {
      if chat.running {
        seenRunning = true
        legacyResult = .idle
        return
      }
      guard chat.ready, !chat.lines.isEmpty else { return }
      if chat.codex {
        let last = try? await chat.rpc.call(
          "thread/turns/list",
          [
            "threadId": chat.sessionID, "sortDirection": "desc", "itemsView": "notLoaded",
            "limit": 1,
          ], timeout: 5)
        guard !Task.isCancelled, !chat.running else { return }
        legacyResult = ReplyState.result(last?.rows("data").first?.str("status") ?? "")
      } else if seenRunning {
        legacyResult = chat.error.isEmpty ? .done : .failed
      }
    }
  #endif
  private var phase: ReplyState {
    #if LEGACY_CORE
      ReplyState.current(chat, fallback: legacyResult)
    #else
      ReplyState.current(chat)
    #endif
  }
  @State private var footerHeight: CGFloat = 86
  @State private var branch = ""
  @State private var branchDirectory = ""
  @State private var recapOpen = false
  private struct BranchRequest: Equatable {
    let path: String
    let running: Bool
  }
  private var header: some View {
    let directory = chat.projectDirectory
    return HStack(spacing: 9) {
      VStack(alignment: .leading, spacing: 2) {
        Text(chat.title).font(.system(size: 14, weight: .bold)).lineLimit(1)
        HStack(spacing: 5) {
          Image(systemName: branch.isEmpty ? "folder" : "arrow.triangle.branch")
            .font(.system(size: 10))
          let folder = directory == NSHomeDirectory() ? "~" : URL(fileURLWithPath: directory).lastPathComponent
          Text(verbatim: branch.isEmpty ? folder : folder + " · " + branch)
            .font(.system(size: 11, design: .monospaced))
        }.foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
      }.contentShape(Rectangle())
        .help("\(chat.title)\n\(directory)")
        .task(id: BranchRequest(path: directory, running: chat.running)) {
          if branchDirectory != directory {
            branchDirectory = directory
            branch = ""
          } else if chat.running && !branch.isEmpty { return }
          let root = URL(fileURLWithPath: directory, isDirectory: true)
          let result = await Task.detached(priority: .utility) {
            (try? ProjectReader.git(root, ["branch", "--show-current"]))?
              .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
          }.value
          if !Task.isCancelled { branch = result }
        }
      Spacer(minLength: 1)
      #if !LEGACY_RUNTIME
        if let label = chat.link.label {
          if chat.link == .stale {
            Button {
              chat.reconcile(force: true)
            } label: {
              Label("重新同步", systemImage: "arrow.clockwise")
            }.help("上次同步未完成，点击重新读取会话").disabled(chat.running)
          } else {
            Label(
              label,
              systemImage: chat.link == .offline ? "bolt.slash" : "arrow.triangle.2.circlepath"
            )
            .font(.caption).foregroundStyle(.secondary).fixedSize()
          }
        }
      #endif
      if !chat.lines.isEmpty && !chat.ready && chat.error.isEmpty {
        ProgressView().controlSize(.small)
      }
      if phase != .idle && phase != .done && available > 820 {
        WhileReadingHistory(follow: $follow) { ReplyBadge(state: phase) }
      }
      if !chat.lines.isEmpty {
        Button { recapOpen.toggle() } label: {
          Image(systemName: "clock.arrow.circlepath").font(.system(size: 14, weight: .medium))
            .frame(width: 30, height: 30).contentShape(Circle())
        }.buttonStyle(.plain).foregroundStyle(.secondary)
          .background { ChromeSurface(Circle(), interactive: true) }
          .accessibilityLabel("会话回顾").accessibilityIdentifier("conversation.recap")
          .help("会话回顾与连接状态")
          .popover(isPresented: $recapOpen, arrowEdge: .bottom) {
            RecapPanel(chat: chat) {
              #if !LEGACY_SHARED_ARRIVAL
                chat.clearSharedArrival()
              #endif
              follow = true
              jump &+= 1
            }
          }
          .onDisappear { recapOpen = false }
      }
      InspectorButtons(selection: panel)
    }.frame(height: 52).padding(.leading, collapsed ? 140 : 16).padding(.trailing, 16)
  }
  private var placeholder: String {
    #if !LEGACY_SUPPLEMENT
      if chat.awaitingSupplement { return "正在确认补充消息…" }
    #endif
    #if !LIVE || !LEGACY_COMPACTION
      if chat.automaticCompaction { return "正在压缩上下文，可继续输入…" }
    #endif
    return chat.running && chat.codex ? "补充当前任务…" : "输入任务…"
  }
  private func approvalCard(_ ask: Consent) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(ask.title).bold()
      ScrollView {
        Text(ask.detail).font(.system(.callout, design: .monospaced)).textSelection(
          .enabled
        )
        .frame(maxWidth: .infinity, alignment: .leading)
      }.hoverScroll().frame(maxHeight: 96)
      HStack {
        Spacer()
        Button("拒绝") {
          if chat.presentsRequest(ask) { chat.respond(ask, allow: false) }
        }
        if ask.yes != nil {
          Button("允许本次") {
            if chat.presentsRequest(ask) { chat.respond(ask, allow: true) }
          }
        }
      }
    }.padding(12).background(
      Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
  }
  #if !LEGACY_CORE && !LEGACY_HISTORY_RESTORE
    @ViewBuilder private var reconnectControl: some View {
      if chat.needsHistoryRestore {
        Button("恢复历史") { Task { await chat.restoreHistory() } }
          .help("以只读模式重新载入本机会话，不发送消息")
      } else {
        Button("重新连接") { chat.retryReading() }.disabled(chat.loadingOlder)
      }
    }
  #endif

  private var composer: some View {
    VStack(spacing: 8) {
      #if !LEGACY_IMAGE_IMPORT_QUEUE
        if chat.importingImages {
          HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text("正在添加图片…")
            Spacer()
            Button("取消") { if chat.acceptsComposerInput { chat.cancelImageImports() } }.accessibilityLabel("取消添加图片")
          }.font(.callout).modifier(ComposerHint())
        }
      #endif
      #if !LEGACY_IMAGE_IMPORT_NOTICE
        if !chat.imageImportError.isEmpty {
          HStack(spacing: 6) {
            Label(chat.imageImportError, systemImage: "photo.badge.exclamationmark")
              .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            Button { chat.imageImportError = "" } label: {
              Image(systemName: "xmark").frame(width: 22, height: 22).contentShape(Rectangle())
            }.buttonStyle(.plain).help("关闭图片提示").accessibilityLabel("关闭图片提示")
          }.font(.callout).foregroundStyle(.orange).modifier(ComposerHint())
        }
      #endif
      #if !LEGACY_SUPPLEMENT
        if !chat.supplementNotice.isEmpty {
          Label(chat.supplementNotice, systemImage: "exclamationmark.triangle")
            .font(.callout).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading).modifier(ComposerHint())
        }
      #endif
      if chat.codex && chat.running && !chat.photos.isEmpty {
        #if LEGACY_SUPPLEMENT_IMAGES
          Text("当前窗口仍在使用旧核心。任务结束后退出并重新打开 Tandem，即可在生成中补充图片。")
            .font(.callout).foregroundStyle(.secondary).modifier(ComposerHint())
        #else
          if chat.choice?.acceptsImages == false {
            Text("当前模型不支持图片。可移除图片补充文字，或等本轮结束后切换模型。")
              .font(.callout).foregroundStyle(.orange).modifier(ComposerHint())
          }
        #endif
      }
      if !chat.error.isEmpty || chat.requests.first != nil {
        VStack(spacing: 5) {
          if !chat.error.isEmpty {
            HStack {
              ScrollView {
                Text(chat.error).foregroundStyle(.orange).textSelection(.enabled).frame(
                  maxWidth: .infinity, alignment: .leading)
              }.hoverScroll().frame(maxHeight: 55)
              #if !LEGACY_CORE
                if chat.codex && !chat.ready && !chat.running {
                  #if LEGACY_HISTORY_RESTORE
                    Button("重新连接") { chat.retryReading() }.disabled(chat.loadingOlder)
                  #else
                    #if LEGACY_SESSION_WRITER
                      reconnectControl
                    #else
                      if chat.requiresAccountConfirmation {
                        if chat.isLocalFirstDraft {
                          Button("用当前账号继续") { Task { await chat.continueFirstDraft() } }
                            .disabled(chat.changingConnection)
                            .help("保留草稿和附件，不会自动发送")
                        }
                      } else {
                        reconnectControl
                      }
                    #endif
                  #endif
                }
              #endif
            }
          }
          if let ask = chat.requests.first {
            #if LEGACY_QUESTIONS
              approvalCard(ask)
            #else
              if let form = ask.form {
                QuestionCard(chat: chat, request: ask, form: form).id(ask.id)
              } else {
                approvalCard(ask)
              }
            #endif
          }
        }.padding(10).chrome(16)
      }
      #if !LEGACY_MESSAGE_QUEUE
        QueuedMessages(chat: chat, sender: sender)
      #endif
      VStack(spacing: 8) {
        if !chat.photos.isEmpty {
          PhotoStrip(items: chat.photos, remove: { id in
            if chat.acceptsComposerInput { sender.removePhoto(id, in: chat) }
          }, onDismiss: { sender.resumeTyping(in: chat) })
          .transition(motion.reveal)
        }
        ComposerLayout(hasLineBreak: DraftHeight.hasLineBreak(chat.draft)) {
          Button(action: addImage) {
            Image(systemName: "plus").font(.system(size: 17, weight: .medium)).frame(
              width: 25, height: 30
            ).contentShape(Rectangle())
          }.buttonStyle(ComposerActionStyle()).foregroundStyle(Color(nsColor: .secondaryLabelColor)).controlHint(
            "添加图片或拖入输入框", shortcut: "⌘V").accessibilityLabel("添加图片")
          Composer(chat: chat, draft: chat.draft, firstPhoto: chat.photos.first?.id,
            commandReturn: commandReturn, sender: sender, send: sendMessage)
            .frame(minWidth: 82, maxWidth: .infinity).overlay(alignment: .leading) {
              if chat.draft.isEmpty {
                Text(placeholder).font(Font(reading.style.font())).lineLimit(1).foregroundStyle(
                  Color(nsColor: .placeholderTextColor)
                )
                .padding(.leading, 5).allowsHitTesting(false).accessibilityHidden(true)
              }
            }
          HStack(spacing: 5) {
            ChatControls(chat: chat) { sender.resumeTyping(in: chat) }
            ModelControl(chat: chat) { sender.resumeTyping(in: chat) }
            if chat.running {
              #if LEGACY_MESSAGE_QUEUE
              if chat.codex && !chat.draft.isEmpty {
                Button { sender.submit(chat) } label: {
                  ComposerActionIcon(name: "arrow.up.circle.fill")
                }.buttonStyle(ComposerActionStyle()).foregroundStyle(Color.accentColor)
                  .disabled(!chat.canSupplement)
                  .help("补充到当前任务，不中断生成").accessibilityLabel("补充到当前任务")
              }
              #endif
              Button {
                if chat.acceptsComposerInput { chat.stop() }
              } label: {
                ComposerActionIcon(name: "stop.circle.fill")
                  .opacity(chat.stopping ? 0.5 : 1)
                  .animation(motion.feedback, value: chat.stopping)
              }.buttonStyle(ComposerActionStyle()).disabled(chat.stopping)
                .controlHint(chat.stopping ? "正在停止…" : "停止生成")
                .accessibilityLabel(chat.stopping ? "正在停止" : "停止生成")
                .transition(motion.fade)
            } else if chat.codex && SlashCommands.matches(chat.draft) {
              CommandButton(chat: chat, commands: sender.commands, sender: sender)
                .transition(motion.fade)
            } else {
              let canSend = chat.canSend
              Button {
                guard !chat.running, !chat.codex || !SlashCommands.matches(chat.draft) else { return }
                sender.submit(chat)
              } label: {
                ComposerActionIcon(name: "arrow.up.circle.fill")
              }.buttonStyle(ComposerActionStyle()).foregroundStyle(
                canSend ? Color.accentColor : Color.secondary.opacity(0.5)
              ).disabled(!canSend)
                .animation(motion.feedback, value: canSend)
                .controlHint(commandReturn ? "发送 · ↩ 换行" : "发送 · ⇧↩ 或 ⌥↩ 换行", shortcut: commandReturn ? "⌘↩" : "↩")
                .accessibilityLabel("发送")
                .transition(motion.fade)
            }
          }
        }
        #if !LEGACY_MESSAGE_QUEUE
          if chat.codex && chat.running && !chat.automaticCompaction && !SlashCommands.matches(chat.draft)
            && (!chat.draft.isEmpty || !chat.photos.isEmpty) {
            RunningActions(chat: chat, sender: sender, commandReturn: commandReturn)
              // The editor takes this row's place immediately on dismissal.
              .transition(.asymmetric(insertion: motion.fade, removal: .identity))
          }
        #endif
      }.padding(.leading, 12).padding(.trailing, 9).padding(.vertical, 7)
        .background { ComposerSurface(sender: sender) }
        .overlay(alignment: .topLeading) {
          SlashPanel(chat: chat, commands: sender.commands, sender: sender)
            .alignmentGuide(.top) { $0[.bottom] + 8 }
        }
      UsageStrip(chat: chat, meter: meter)
    }.frame(maxWidth: reading.style.column).padding(.horizontal, 24).padding(.bottom, 13)
  }
  private var promptPreview: Outgoing? {
    guard chat.running, chat.promptID.isEmpty, chat.activeTurn.isEmpty else { return nil }
    #if !LEGACY_PROMPT
      // A queued prompt can start before SwiftUI sees an idle frame.
      guard chat.pendingUser?.id == outgoing?.row.id else { return nil }
    #endif
    return outgoing
  }
  private var feed: some View {
    Timeline(
      // The local user row replaces the preview before turn/start. A server echo
      // can clear promptID in that same frame, by which point activeTurn is set.
      chat: chat, pending: promptPreview,
      arriving: arrivingIndex,
      phase: phase, jump: jump, footer: footerHeight, follow: $follow, returnControl: returnControl
    )
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .overlay {
      if chat.lines.isEmpty && outgoing == nil && !chat.running { HistoryPlaceholder(chat: chat) }
    }
    #if LEGACY_CORE
      .task(id: [chat.ready, chat.running]) { await legacyStatus() }
    #endif
    .task(id: outgoing?.row.id) {
      guard outgoing != nil else { return }
      try? await Task.sleep(for: .milliseconds(420))
      if !Task.isCancelled { arrivingIndex = nil }
    }
    .onChange(of: chat.running) { _, running in
      if !running {
        outgoing = nil
        arrivingIndex = nil
      }
    }
    .overlay(alignment: .bottom) {
      JumpToBottom(follow: $follow, control: returnControl, chat: chat, notices: notices)
        .padding(.bottom, footerHeight + 10)
    }
    .overlay(alignment: .bottom) {
      composer.frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) {
          ceil($0.size.height)
        } action: { h in
          if h > 0 { footerHeight = h }
        }
        .background {
          ComposerBackdrop().allowsHitTesting(false)
        }
    }
  }
  var body: some View {
    let inspector = panel.wrappedValue
    let dockWidth = available > 920 ? inspectorWidth + 10 : 0
    feed
      .animation(motion.panel) { content in
        content.modifier(ReadingColumnShift(sidebar: !collapsed, sidebarWidth: sidebarWidth,
          inspector: inspector != nil, inspectorWidth: dockWidth, column: reading.style.column))
      }
      // Keep the first message reachable even when the scroller is at
      // zero. The feed already reserves the title bar's height.
      .padding(.top, finding ? Self.findSpace : 0)
      .padding(.trailing, inspector != nil ? dockWidth : 0)
      .onChange(of: finding) { _, active in
        if active && available <= 920 { panel.wrappedValue = nil }
      }
      .overlay(alignment: .trailing) {
        ZStack(alignment: .trailing) {
          if inspector != nil {
            InspectorPane(chat: chat, selection: panel, coversMessages: available <= 920)
              .frame(width: inspectorWidth).padding(.trailing, 10).padding(.bottom, 10).padding(
                .top, 53 + (finding ? Self.findSpace : 0)
              )
              .transition(motion.panelTransition(from: .trailing))
          }
        }
        .animation(motion.panel, value: inspector != nil)
        .allowsHitTesting(inspector != nil)
      }
      .overlay(alignment: .top) {
        Rectangle().fill(Color(nsColor: .textBackgroundColor)).frame(height: 60)
          .softWindowEdges()
          .mask(
            LinearGradient(
              stops: [
                .init(color: .black, location: 0),
                .init(color: .black.opacity(0.99), location: 0.68),
                .init(color: .clear, location: 1),
              ], startPoint: .top, endPoint: .bottom)
          )
          .allowsHitTesting(false)
      }
      .overlay(alignment: .top) { header }
      .onGeometryChange(for: CGFloat.self) {
        $0.size.width
      } action: {
        available = $0
      }
      .ignoresSafeArea(.container, edges: .top)
  }
}

// Leave the transcript directly behind the native glass. Only the unglazed
// usage labels need a soft fade, independent of the editor's growing height.
private struct ComposerBackdrop: View {
  private var glass = GlassMode()
  private let canvas = Color(nsColor: .textBackgroundColor)

  var body: some View {
    if glass.active {
      LinearGradient(stops: [
        .init(color: .clear, location: 0),
        .init(color: canvas, location: 0.42),
        .init(color: canvas, location: 1),
      ], startPoint: .top, endPoint: .bottom)
        .frame(maxWidth: 864).frame(height: 50)
        .softWindowEdges().frame(maxHeight: .infinity, alignment: .bottom)
    } else {
      VStack(spacing: 0) {
        LinearGradient(colors: [.clear, canvas], startPoint: .top, endPoint: .bottom).frame(height: 16)
        canvas
      }.padding(.top, -16).softWindowEdges()
    }
  }
}

private struct ComposerHint: ViewModifier {
  func body(content: Content) -> some View {
    content.background {
      ChromeSurface(RoundedRectangle(cornerRadius: 14))
        .padding(.vertical, -3).allowsHitTesting(false)
    }
  }
}

struct NativeHover: ViewModifier {
  @State private var inside = false
  func body(content: Content) -> some View {
    content
      .scrollIndicators(inside ? .visible : .hidden, axes: .vertical)
      .scrollIndicatorsFlash(trigger: inside)
      .background(HoverRegion(inside: $inside))
  }
}
extension View {
  func hoverScroll() -> some View { modifier(NativeHover()) }
}
struct HoverRegion: NSViewRepresentable {
  @Binding var inside: Bool
  var message = false
  var identifier: String?
  final class Region: NSView {
    var change: ((Bool) -> Void)?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    private var message = false
    func installTracking(message: Bool) {
      self.message = message
      // AppKit keeps an inVisibleRect area up to date as the clip changes.
      var options: NSTrackingArea.Options = [.mouseEnteredAndExited, .inVisibleRect]
      if message {
        // A non-clipping AppKit view can inherit the entire scroll clip as
        // its visibleRect. Keep the tracking area inside this message.
        clipsToBounds = true
        options.insert(.activeInKeyWindow)
      } else {
        options.formUnion([.activeAlways, .mouseMoved, .enabledDuringMouseDrag])
      }
      addTrackingArea(NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil))
    }
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      if message && window?.isKeyWindow == true {
        DispatchQueue.main.async { [weak self] in self?.syncPointer() }
      }
    }
    override func updateTrackingAreas() {
      super.updateTrackingAreas()
      if !message {
        DispatchQueue.main.async { [weak self] in self?.syncPointer() }
      }
    }
    func syncPointer() {
      guard let window, !message || window.isKeyWindow else { return }
      let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
      change?(!isHiddenOrHasHiddenAncestor && bounds.contains(point) && visibleRect.contains(point))
    }
    override func mouseEntered(with event: NSEvent) { change?(true) }
    override func mouseMoved(with event: NSEvent) { change?(true) }
    override func mouseExited(with event: NSEvent) { change?(false) }
  }
  func makeNSView(context: Context) -> Region {
    let view = Region()
    if let identifier { view.identifier = .init(identifier) }
    view.installTracking(message: message)
    return view
  }
  func updateNSView(_ view: Region, context: Context) {
    view.change = { value in if inside != value { inside = value } }
  }
}

// Keep the first scroll away from the bottom local to the two controls.
// Reading follow in Conversation.body would also invalidate the composer.
private struct WhileReadingHistory<Content: View>: View {
  @Binding var follow: Bool
  @ViewBuilder var content: () -> Content
  var body: some View {
    if !follow { content() }
  }
}

struct JumpToBottom: View {
  @Binding var follow: Bool
  @Environment(\.colorScheme) private var scheme
  private var motion = InterfaceMotion()
  @ObservedObject var control: ReturnControl
  @ObservedObject var chat: Chat
  var notices: ReplyNotices? = nil
  private var arrival: String? {
    #if LEGACY_SHARED_ARRIVAL
      nil
    #else
      chat.sharedArrival
    #endif
  }
  var body: some View {
    let hidden = follow && !control.restoring
    let firstUnread = hidden ? nil : arrival
    ZStack(alignment: .bottom) {
      HStack(spacing: 7) {
        #if !LEGACY_SHARED_ARRIVAL
          if let arrival = firstUnread {
            HStack(spacing: 0) {
              Button { control.scroll?.revealSharedArrival(arrival) } label: {
                Label("从新消息读起", systemImage: "bookmark.fill")
                  .padding(.leading, 11).padding(.trailing, 4).frame(height: 29)
                  .contentShape(Rectangle())
              }
              .help("跳到离开期间收到的第一条新消息")
              .accessibilityIdentifier("conversation.sharedArrival")
              Button {
                if let current = chat.sharedArrival, SourceText.identical(current, arrival) { chat.clearSharedArrival() }
              } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                  .foregroundStyle(.secondary).frame(width: 26, height: 29).contentShape(Rectangle())
              }
              .accessibilityLabel("关闭新消息提示")
            }
            .buttonStyle(.plain).font(.system(size: 12, weight: .medium))
            .background { ChromeSurface(Capsule(), interactive: true) }
            .transition(motion.fade)
          }
        #endif
        jumpButton(hidden: hidden, unread: firstUnread != nil)
      }
      notices?.padding(.horizontal, 12).padding(.bottom, hidden ? 0 : 37)
    }
  }
  private func jumpButton(hidden: Bool, unread: Bool) -> some View {
    let expanded = unread || control.pending
    return Button {
      control.scroll?.returnToLatest()
    } label: {
      HStack(spacing: 5) {
        Image(systemName: "arrow.down").font(.system(size: 14, weight: .semibold))
        if expanded {
          Text(unread ? "回到最新" : "查看新内容").font(.system(size: 12, weight: .medium))
            .transition(.opacity)
        }
      }
      .padding(.horizontal, expanded ? 11 : 0)
      .frame(minWidth: 29, minHeight: 29)
      .contentShape(Capsule())
    }
    .buttonStyle(.plain)
    .foregroundStyle(scheme == .dark ? Color.white : Color.black.opacity(0.84))
    .background { ChromeSurface(Capsule(), interactive: true) }
    .animation(hidden ? nil : motion.feedback, value: expanded)
    .help("回到最新消息  ⌥⌘↓")
    .accessibilityLabel(!unread && control.pending ? "查看新内容，回到最新消息" : "回到最新消息")
    // Keep the button laid out so that the first scroll doesn't have to
    // construct it. A pending restore can move a pinned preview off the bottom.
    .disabled(hidden)
    .allowsHitTesting(!hidden)
    .accessibilityHidden(hidden)
    .animation(motion.feedback) { $0.opacity(hidden ? 0 : 1) }
  }
}

extension View {
  fileprivate func softWindowEdges() -> some View {
    mask {
      HStack(spacing: 0) {
        LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
          .frame(width: 32)
        Color.black
        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
          .frame(width: 32)
      }
    }
  }
}
