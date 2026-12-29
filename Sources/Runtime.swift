import Foundation
import Observation

// Transport state is independent of the outcome of a prompt.
enum AgentLink: Equatable {
  case normal, refreshing, stale
  case reconnecting(Int)
  case offline, occupied, missingHistory
  var label: String? {
    switch self {
    case .normal: nil
    case .refreshing: "同步中"
    case .stale: "同步未完成"
    case .reconnecting(let attempt): "重连中 · \(attempt)/3"
    case .offline: "连接中断"
    case .occupied: "会话占用中"
    case .missingHistory: "历史待恢复"
    }
  }
}

struct TurnResult: Sendable, Equatable {
  let status: String
  var message = ""
  var completedAt: Date?
  var terminal: Bool { ["completed", "failed", "interrupted"].contains(status) }
  var label: String {
    switch status {
    case "completed": "已完成"
    case "interrupted": "已停止"
    case "failed": "执行失败"
    default: "结果待确认"
    }
  }

  static func codex(_ turn: JSON) -> Self {
    var result = Self(status: turn.str("status"))
    // Turn timestamps are Unix seconds, unlike per-item millisecond timestamps.
    if result.terminal, let seconds = WireJSON.integerID(turn["completedAt"]),
      (1...253_402_300_799).contains(seconds) {
      result.completedAt = Date(timeIntervalSince1970: TimeInterval(seconds))
    }
    guard result.status == "failed" else { return result }
    let error = turn.obj("error")
    let code = error.str("codexErrorInfo")
    let hint: String
    switch code {
    case "usageLimitExceeded", "sessionBudgetExceeded", "apiKeySpendLimitExceeded",
      "projectSpendLimitExceeded", "organizationSpendLimitExceeded", "gatewaySpendLimitExceeded":
      hint = "额度已用完，请检查当前账号的用量。"
    case "unauthorized": hint = "登录已失效，请检查 Codex 登录状态。"
    case "rateLimitExceeded", "serverOverloaded": hint = "服务繁忙，请稍后再试。"
    case "contextWindowExceeded": hint = "上下文已满，请精简内容或新建会话。"
    default: hint = ""
    }
    let description = [hint, error.str("message")].filter { !$0.isEmpty }.joined(separator: " ")
    result.message = description.isEmpty ? "本轮执行失败" : description
    return result
  }

  static func acp(_ reason: String) -> Self {
    switch reason {
    case "end_turn": Self(status: "completed")
    case "cancelled": Self(status: "interrupted")
    case "": Self(status: "unknown", message: "未收到本轮结束原因。")
    default: Self(status: "failed", message: reason)
    }
  }
}

enum AgentEvent {
  case item(Line, final: Bool)
  case delta(id: String, kind: Line.Kind, text: String, command: Bool = false)
  case finished(TurnResult)
  case disconnected(String)
}

extension Line {
  // The normal separator is surrounded by ASCII. With Unicode neighbors,
  // a slash can belong to a larger Character. Keep the original split there.
  var turnKey: Substring {
    let bytes = id.utf8
    guard let index = bytes.firstIndex(of: UInt8(ascii: "/")) else { return id[...] }
    let after = bytes.index(after: index)
    if (index == id.startIndex || bytes[bytes.index(before: index)] < 128)
      && (after == id.endIndex || bytes[after] < 128) { return id[..<index] }
    return id.prefix { $0 != "/" }
  }
  var turnID: String { String(turnKey) }
  // The prefix includes a slash already verified by Line.turnKey. A
  // non-ASCII suffix could combine with that slash. Always run the full
  // Character-aware split then, and for non-contiguous or different bytes.
  static func hasTurnPrefix(_ id: String, _ prefix: Substring) -> Bool {
    id.utf8.withContiguousStorageIfAvailable { bytes in
      let n = prefix.utf8.count
      guard n <= bytes.count, n == bytes.count || bytes[n] < 128,
        let start = bytes.baseAddress else { return false }
      return prefix.utf8.withContiguousStorageIfAvailable { key in
        guard let source = key.baseAddress else { return false }
        return memcmp(start, source, n) == 0
      } == true
    } == true
  }
  func sameCommand(as other: Line) -> Bool {
    let n = Int(commandHeaderBytes)
    return n > 0 && commandHeaderBytes == other.commandHeaderBytes
      && SourceText.identical(id, other.id)
      && text.utf8.prefix(n).elementsEqual(other.text.utf8.prefix(n))
  }
  mutating func reconcileText(with old: Line, final: Bool) {
    // A replay can renumber items. Never fill a different message type
    // from the old occupant. A review is a snapshot, never a delta.
    guard kind == old.kind, activity?.kind != .review, old.activity?.kind != .review else { return }
    if activity?.external != nil || old.activity?.external != nil {
      // The rollout can still list a completed call as active, even in
      // an interrupted turn. An explicit final snapshot always replaces it,
      // including corrections which remove all previously visible output.
      guard let current = activity, let source = current.external, current.state == .active,
        let previous = old.activity, previous.external == source, !current.title.isEmpty,
        !id.hasSuffix("/"), !id.hasPrefix("/"), SourceText.identical(id, old.id),
        SourceText.identical(current.title, previous.title) else { return }
      switch previous.state {
      case .done, .failed, .declined: self = old
      case .active where !final && source == .mcp && text.isEmpty: text = old.text
      default: break
      }
      return
    }
    guard commandOutput != .none else {
      if old.commandOutput == .none,
        text.isEmpty || (!final && SourceText.replaysPrefix(text, of: old.text))
      {
        text = old.text
      }
      return
    }
    guard commandHeaderBytes > 0 else { return }
    // A terminal turn can still carry an older, explicitly active command,
    // especially after interruption. Preserve the confirmed item, while
    // allowing the turn itself to settle and report its actual outcome.
    if !commandOutput.finished, old.commandOutput.finished,
      !final || activity?.state == .active, sameCommand(as: old)
    {
      self = old
      return
    }
    // A supplied final aggregate is authoritative, including an empty
    // string, a shorter prefix ending in LF, or an equivalent spelling.
    if commandOutput == .complete || (final && commandOutput == .partial) {
      if SourceText.identical(text, old.text) { text = old.text }
      return
    }
    let n = Int(commandHeaderBytes)
    if old.commandOutput == .fragment {
      // Only stdout identified by the transport can precede its command.
      if commandOutput == .omitted || commandOutput == .completeOmitted {
        text += old.text
      } else if SourceText.replaysPrefix(String(decoding: text.utf8.dropFirst(n), as: UTF8.self),
        of: old.text)
      {
        text = String(decoding: text.utf8.prefix(n), as: UTF8.self) + old.text
      }
      return
    }
    guard old.commandHeaderBytes == commandHeaderBytes else { return }
    if SourceText.starts(old.text, with: text)
      || (commandOutput == .partial && old.text.hasPrefix(text)
        && old.text.utf8.prefix(n).elementsEqual(text.utf8.prefix(n))) {
      text = old.text
    }
  }
  mutating func reconcileImages(with old: Line, unique: @autoclosure () -> Bool = true) {
    guard kind == old.kind else { return }
    // Replayed user images get new transport UUIDs. Keep the thumbnails
    // and distinct occurrences only for the same ordered bytes.
    if !photos.isEmpty {
      guard kind == .user, photos.count == old.photos.count else { return }
      // A zero-byte slot alone is not evidence. Only fill it for the same
      // item and source, with at least one matching nonempty slot.
      let gaps = photos.contains { $0.data.isEmpty } && photos.contains { !$0.data.isEmpty }
        && old.photos.allSatisfy { !$0.data.isEmpty }
        && SourceText.identical(id, old.id) && SourceText.identical(text, old.text)
        && !turnKey.isEmpty && id.utf8.count > turnKey.utf8.count + 1
        && !id.hasSuffix("/pending") && unique()
      if photos.elementsEqual(old.photos, by: { (gaps && $0.data.isEmpty) || $0.data == $1.data }) {
        photos = old.photos
      }
      return
    }
    if kind != .user {
      // An explicit savedPath replaces the embedded payload. Only an
      // incomplete replay inherits the previous source for this item.
      guard kind == .tool, label == "imageGeneration", old.label == label,
        activity?.paths.isEmpty == true, SourceText.identical(id, old.id) else { return }
      if let paths = old.activity?.paths, !paths.isEmpty {
        activity?.paths = paths
        return
      }
    }
    photos = old.photos
  }
  func sameContent(as other: Line) -> Bool {
    id == other.id && kind == other.kind && label == other.label
      && commandHeaderBytes == other.commandHeaderBytes
      && commandOutput.finished == other.commandOutput.finished
      && SourceText.identical(text, other.text)
      && activity == other.activity && suggestions == other.suggestions
      && photos.elementsEqual(other.photos) { $0.data == $1.data }
  }
}

extension HistoryPage {
  typealias Tail = (start: Int, lines: [Line], initial: Set<Substring>?, unique: Bool)

  // A nil tail is itself a result. Do not repeat a verified no-op on
  // the main actor, or keep the old rows alive through publication.
  struct Prepared: Sendable {
    let revision: Int
    let tail: Tail?
  }
  #if compiler(>=6.2)
    @concurrent
  #endif
  nonisolated func preparing(_ old: [Line], unique: Bool, revision: Int) async -> Prepared? {
    guard !Task.isCancelled else { return nil }
    let tail = reconciledTail(with: old, unique: unique)
    return Prepared(revision: revision, tail: tail)
  }

  // No requested turn may start in the retained prefix, even when its
  // last few IDs match. Verify that prefix before trying the aligned case.
  private func firstAffected(_ old: [Line], _ requested: Set<Substring>) -> Int {
    var previous: Substring?
    for i in old.indices {
      let id = old[i].id
      if let previous, Line.hasTurnPrefix(id, previous) { continue }
      let key = old[i].turnKey
      if requested.contains(key) { return i }
      previous = key.endIndex == id.endIndex ? nil : id[...key.endIndex]
    }
    return old.endIndex
  }

  // nil needs the full join. An empty replacement is a verified replay.
  // Otherwise keep the original rows up to the first differing item.
  private func orderedTail(_ old: [Line], from start: Int) -> [Line]? {
    var previous: Substring?
    var cursor = 0, terminal = false, changed = false, omittedPhoto = false
    var edits = [Line]()
    for i in lines.indices {
      let id = lines[i].id
      if previous.map({ Line.hasTurnPrefix(id, $0) }) != true {
        let key = lines[i].turnKey
        while cursor < turnIDs.count && turnIDs[cursor] != key { cursor += 1 }
        guard cursor < turnIDs.count else { return nil }
        terminal = results[turnIDs[cursor]]?.terminal == true
        omittedPhoto = false
        previous = key.endIndex == id.endIndex ? nil : id[...key.endIndex]
      }
      if terminal, lines[i].kind == .user {
        // A later item can identify the true owner of a local image.
        // The full join checks all the user items of this turn together.
        if omittedPhoto && !lines[i].photos.isEmpty { return nil }
        if lines[i].photos.isEmpty && !old[start + i].photos.isEmpty { omittedPhoto = true }
      }
      if old[start + i].sameContent(as: lines[i]) {
        if !edits.isEmpty { edits.append(old[start + i]) }
      } else {
        let live = old[start + i]
        var row = lines[i]
        if edits.isEmpty { edits.reserveCapacity(lines.count - i) }
        row.reconcileImages(with: live)
        row.reconcileText(with: live, final: terminal)
        if !changed { changed = !live.sameContent(as: row) }
        edits.append(row)
      }
    }
    return changed ? edits : []
  }

  // A text-only echo can temporarily hold the question's local images
  // when supplements use the same text. Reconcile only within one turn.
  private func promptPhotos(_ old: [Line], previous: [Int], fresh: [Int],
    byID: [String: Int], turn: String) -> (source: Int, target: Int)?
  {
    guard let source = previous.first(where: { old[$0].kind == .user }),
      !old[source].photos.isEmpty else { return nil }
    let local = old[source]
    let prior = previous.filter { old[$0].kind == .user }
    let users = fresh.filter { lines[$0].kind == .user }
    guard prior.count > 1, prior.dropFirst().allSatisfy({
      old[$0].photos.isEmpty && old[$0].id != local.id
    }) else { return nil }
    let pictured = users.filter { !lines[$0].photos.isEmpty }
    if let target = pictured.first {
      // No other user item had photos. The full original image sequence
      // is now explicit on a different, previously text-only item.
      guard !local.text.isEmpty, pictured.count == 1, lines[target].id != local.id,
        SourceText.identical(lines[target].text, local.text),
        lines[target].photos.elementsEqual(local.photos, by: { $0.data == $1.data }),
        prior.dropFirst().contains(where: { SourceText.identical(old[$0].id, lines[target].id)
          && SourceText.identical(old[$0].text, local.text) }),
        users.contains(where: { SourceText.identical(lines[$0].id, local.id)
          && SourceText.identical(lines[$0].text, local.text) }) else { return nil }
      return (source, target)
    }
    // A synthetic pending ID has no server counterpart. Require one new
    // first user item and the same other user IDs and source bytes,
    // regardless of the order in which their live echoes arrived.
    guard SourceText.identical(local.id, turn + "/pending"), let target = users.first,
      byID.count == previous.count, byID[lines[target].id] == nil, users.count == prior.count,
      SourceText.identical(lines[target].text, local.text),
      users.dropFirst().allSatisfy({ j in
        guard let i = byID[lines[j].id], i != source, old[i].kind == .user else { return false }
        return SourceText.identical(old[i].id, lines[j].id) && SourceText.identical(old[i].text, lines[j].text)
      }) else { return nil }
    return (source, target)
  }

  // Persisted items can be renumbered by Codex after the live process exits.
  // Join by turn first. Inside an unfinished turn protect streamed content.
  // A nil tail leaves the transcript revision untouched. Page metadata
  // still advances even if every line is already current.
  func reconciledTail(with old: [Line], unique: Bool = false) -> Tail? {
    let requested = Set(turnIDs.map { $0[...] })
    let start = firstAffected(old, requested)
    // Check all row IDs before examining any payload. Without a uniqueness
    // proof, retain the original first-occurrence positions for a failed join.
    let aligned = requested.count == turnIDs.count && !lines.isEmpty
      && lines.count == old.count - start && lines.last?.id == old.last?.id
      && lines.indices.allSatisfy { SourceText.identical(lines[$0].id, old[start + $0].id) }
    var seen = Set<String>()
    var selected: [Int]?
    if aligned && !unique {
      seen.reserveCapacity(lines.count)
      selected = lines.indices.filter { seen.insert(lines[$0].id).inserted }
    }
    if aligned, unique || selected?.count == lines.count, let edits = orderedTail(old, from: start) {
      return edits.isEmpty ? nil : (old.count - edits.count, edits, nil, unique)
    }
    var grouped = [Substring: [Int]]()
    var merged = [Line]()
    // Turns can be interleaved. Leave the untouched prefix in place,
    // and keep later unrelated rows in order before the refreshed turns.
    for i in start..<old.endIndex {
      let key = old[i].turnKey
      if requested.contains(key) {
        grouped[key, default: []].append(i)
      } else {
        merged.append(old[i])
      }
    }
    var incoming = [Substring: [Int]]()
    if let selected {
      for i in selected { incoming[lines[i].turnKey, default: []].append(i) }
    } else {
      seen.reserveCapacity(lines.count)
      for i in lines.indices where seen.insert(lines[i].id).inserted {
        incoming[lines[i].turnKey, default: []].append(i)
      }
    }
    merged.reserveCapacity(merged.count + seen.count)
    for id in turnIDs {
      let key = id[...]
      guard let fresh = incoming[key] else {
        for i in grouped.removeValue(forKey: key) ?? [] { merged.append(old[i]) }
        continue
      }
      guard let previous = grouped.removeValue(forKey: key) else {
        for i in fresh { merged.append(lines[i]) }
        continue
      }
      // Incoming IDs are unique. Use positions only after proving
      // one-to-one identity; a reorder or duplicate needs the ID map.
      let aligned = previous.elementsEqual(fresh, by: { old[$0].id == lines[$1].id })
      let byID = aligned ? [:] : Dictionary(
        previous.map { (old[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
      let terminal = results[id]?.terminal == true
      let photos = terminal
        ? promptPhotos(old, previous: previous, fresh: fresh, byID: byID, turn: id) : nil
      for (offset, current) in fresh.enumerated() {
        var row = lines[current]
        if let index = aligned ? previous[offset] : byID[row.id] {
          let live = old[index]
          if live.sameContent(as: row) {
            row = live
          } else {
            if photos?.source != index {
              row.reconcileImages(with: live,
                unique: seen.count == lines.count && (aligned || byID.count == previous.count))
            }
            row.reconcileText(with: live, final: terminal)
          }
        } else if let photos, photos.target == current {
          row.reconcileImages(with: old[photos.source])
        }
        merged.append(row)
      }
      if !aligned && !terminal {
        for i in previous where !seen.contains(old[i].id) { merged.append(old[i]) }
      }
    }
    // The read is the tail. Preserve everything previously paged in before it.
    if old[start...].elementsEqual(merged, by: { $0.sameContent(as: $1) }) { return nil }
    // From an empty transcript, every output ID came from the unique
    // incoming set and each turn was visited at most once. Empty turns
    // may overstate coverage, so only a negative lookup is conclusive.
    let initial = old.isEmpty && requested.count == turnIDs.count && requested.count <= merged.count
      ? requested : nil
    return (start, merged, initial, initial != nil)
  }

  mutating func prepend(_ page: Self) {
    let existing = Set(turnIDs)
    turnIDs.insert(contentsOf: page.turnIDs.filter { !existing.contains($0) }, at: 0)
    lines.insert(contentsOf: page.lines.filter { !existing.contains($0.turnID) }, at: 0)
    durations.merge(page.durations) { current, _ in current }
    results.merge(page.results) { current, _ in current }
    next = page.next
  }
}

// Only the corresponding time label reads each key. A correction should
// neither republish Chat nor replace any mounted transcript rows.
final class TurnValues<Value: Equatable>: Observable {
  private var values = [String: Value]()
  private var changes: ObservationRegistrar?

  subscript(turn: String) -> Value? {
    get {
      // Track even missing metadata so late timing data can appear in place.
      if changes == nil { changes = ObservationRegistrar() }
      changes?.access(self, keyPath: \.[turn])
      return values[turn]
    }
    set {
      guard values[turn] != newValue else { return }
      if let changes {
        changes.withMutation(of: self, keyPath: \.[turn]) { values[turn] = newValue }
      } else {
        values[turn] = newValue
      }
    }
  }

  func merge(_ incoming: [String: Value], uniquingKeysWith choose: (Value, Value) -> Value) {
    // No label has read this store yet. The initial snapshot can share
    // its dictionary, even when the full thread arrived in one read.
    if changes == nil {
      if values.isEmpty { values = incoming }
      else { values.merge(incoming, uniquingKeysWith: choose) }
      return
    }
    for (turn, value) in incoming {
      self[turn] = values[turn].map { choose($0, value) } ?? value
    }
  }
}
