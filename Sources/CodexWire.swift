#if TANDEM_RUST
  import CTandemWire
  import Foundation

  // No AppKit or RPC dependency. Buffers are private to one serial reader.
  // Only owned strings and ranges into the original Data leave decode().
  struct CodexWire {
    struct Delta: Sendable {
      let method: String
      let threadID: String
      let turnID: String
      let itemID: String
      let text: String
    }
    enum Batch: Sendable {
      case deltas([Delta])
      case original(Range<Data.Index>)
    }

    private var rows = [TandemWireRow](repeating: .init(), count: 512)
    private var storage = [UInt8](repeating: 0, count: Int(TANDEM_WIRE_MAX_BYTES))

    // No events are published until the entire result has been checked.
    // Oversize input, too many lines or an ABI error use Foundation once.
    mutating func decode(_ data: Data) -> [Batch]? {
      guard !data.isEmpty, data.count <= storage.count else { return nil }
      let count = data.withUnsafeBytes { raw in
        rows.withUnsafeMutableBufferPointer { out in
          storage.withUnsafeMutableBufferPointer { bytes in
            tandem_decode(raw.bindMemory(to: UInt8.self).baseAddress, raw.count,
              out.baseAddress, out.count, bytes.baseAddress, bytes.count)
          }
        }
      }
      guard count > 0, count <= rows.count else { return nil }
      var result = [Batch]()
      var deltas = [Delta]()
      var start = data.startIndex
      var cursor = 0
      func flush() {
        if !deltas.isEmpty {
          result.append(.deltas(deltas))
          deltas = []
        }
      }
      for row in rows.prefix(Int(count)) {
        let end = start + Int(row.line_length)
        guard data.startIndex + Int(row.line_start) == start, end < data.endIndex, data[end] == 10
        else { return nil }
        defer { start = end + 1 }
        let method: String
        switch row.kind {
        case 0:
          flush()
          result.append(.original(start..<end))
          continue
        case 1: method = "item/agentMessage/delta"
        case 2: method = "item/commandExecution/outputDelta"
        case 3: method = "item/plan/delta"
        default: return nil
        }
        let turn = cursor + Int(row.thread_length)
        let item = turn + Int(row.turn_length)
        let text = item + Int(row.item_length)
        let next = text + Int(row.text_length)
        guard next <= data.count, next - cursor <= Int(row.line_length),
          let threadID = String(validating: storage[cursor..<turn], as: UTF8.self),
          let turnID = String(validating: storage[turn..<item], as: UTF8.self),
          let itemID = String(validating: storage[item..<text], as: UTF8.self),
          let delta = String(validating: storage[text..<next], as: UTF8.self)
        else { return nil }
        deltas.append(Delta(method: method, threadID: threadID, turnID: turnID,
          itemID: itemID, text: delta))
        cursor = next
        // Bound work per MainActor hop even on a sustained burst of tiny deltas.
        if deltas.count == 64 { flush() }
      }
      guard start == data.endIndex else { return nil }
      flush()
      return result
    }
  }
#endif
