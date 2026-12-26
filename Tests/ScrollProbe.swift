#if SCROLL_TEST
  import Foundation

  // Each submit is one outermost main-thread operation, including any
  // reentrant work it drains. Subtimers overlap it and must not be added to it.
  struct ScrollProbe {
    var scroll = [Double]()
    var prefetch = [Double]()
    var measure = [Double]()
    var offsets = [Double]()
    var mounts = [Double]()
    var scrollMisses = 0
    var scrollMounts = 0
    var discarded = 0

    // Save only indices during the replay. Retaining a copy of the arrays
    // would force copy-on-write on the next mount in the measured interval.
    struct Cursor {
      fileprivate let mounts: Int
      fileprivate let offsets: Int
    }
    var cursor: Cursor { Cursor(mounts: mounts.count, offsets: offsets.count) }
    func reportReturn(from start: Cursor, to end: Cursor) {
      func show(_ label: String, _ samples: ArraySlice<Double>) {
        print("return nested", label, "count", samples.count, "sum ms", samples.reduce(0, +),
          "max ms", samples.max() ?? 0)
      }
      show("mount", mounts[start.mounts..<end.mounts])
      show("offsets", offsets[start.offsets..<end.offsets])
    }

    static func overlapMS(_ span: Range<UInt64>, _ window: Range<UInt64>) -> Double {
      let overlap = span.clamped(to: window)
      return Double(overlap.upperBound - overlap.lowerBound) / 1e6
    }

    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    static func ms(_ start: UInt64) -> Double { Double(now() - start) / 1e6 }
    @MainActor static var onSubmit: ((TimelineWork, Range<UInt64>) -> Void)?
    @MainActor mutating func record(_ work: TimelineWork, _ start: UInt64, mountStart: Int) {
      let end = Self.now()
      let elapsed = Double(end - start) / 1e6
      Self.onSubmit?(work, start..<end)
      switch work {
      case .scroll:
        scroll.append(elapsed)
        if mounts.count > mountStart {
          scrollMisses += 1
          scrollMounts += mounts.count - mountStart
        }
      case .prefetch: prefetch.append(elapsed)
      case .measurement: measure.append(elapsed)
      default: break
      }
    }

    func report() {
      func show(_ title: String, _ samples: [Double]) {
        let ordered = samples.sorted()
        guard !ordered.isEmpty else { return }
        let stats = [0.50, 0.95, 0.99, 1].map {
          String(format: "%.3f", ordered[Int(ceil($0 * Double(ordered.count))) - 1])
        }
        print("probe", title, ordered.count, "ms p50/p95/p99/max", stats,
          ">4/8", ordered.filter { $0 > 4 }.count, ordered.filter { $0 > 8 }.count,
          "sum", String(format: "%.2f", ordered.reduce(0, +)))
      }
      show("scroll", scroll)
      show("prefetch", prefetch)
      show("measure", measure)
      show("offsets", offsets)
      show("mount", mounts)
      print("scrolls requiring synchronous mounts", scrollMisses, "rows", scrollMounts)
      print("same-pass host discards", discarded)
    }
  }
#endif
