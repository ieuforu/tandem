import Foundation

@main struct DraftTest {
  static func main() {
    // Some input methods publish intermediate candidates before the
    // rejection arrives. Others publish only after the user confirms.
    for eager in [true, false] {
      for base in ["", "abc", "🙂e\u{301}", "a\n"] {
        for prompt in ["failed", "中\r", "a\nb", "🙂e\u{301}"] {
          let previous = eager ? base + "zh" : base
          let restored = previous.isEmpty ? prompt : prompt + "\n" + previous
          let marked = base + "zhong"
          let draft = DraftRecovery.merge(marked, replacing: previous, in: restored)!
          precondition(draft.utf8.elementsEqual((prompt + "\n" + marked).utf8))
          let confirmed = DraftRecovery.merge(base + "中", replacing: marked, in: draft)!
          precondition(confirmed.utf8.elementsEqual((prompt + "\n" + base + "中").utf8))
          let direct = DraftRecovery.merge(base + "中", replacing: previous, in: restored)!
          precondition(direct.utf8.elementsEqual(confirmed.utf8))
          let cancelled = DraftRecovery.merge("", replacing: marked, in: draft)!
          precondition(cancelled.utf8.elementsEqual(prompt.utf8))
        }
      }
    }
    // A matching substring without the separator, an empty prefix, and
    // canonically equivalent spellings are not a restoration.
    for (model, previous) in [("old", "old"), ("prefixold", "old"), ("\nold", "old"),
      ("first\nother", "old"), ("first\né", "e\u{301}"), ("first\na\u{340}", "a\u{300}")] {
      precondition(DraftRecovery.merge("new", replacing: previous, in: model) == nil)
    }
    // The send cleared the model. A keystroke before or after the editor
    // resets its snapshot must never restore the sent prompt.
    for previous in ["sent", ""] {
      precondition(DraftRecovery.merge("next", replacing: previous, in: "") == nil)
    }
    print("PASS 32 draft recovery paths, exact suffix matching and edits after send")
  }
}
