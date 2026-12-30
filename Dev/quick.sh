#!/bin/bash
# Fast Linux checks. No app build, Apple SDK, Codex account or benchmark.
set -euo pipefail
cd "$(dirname "$0")/.."

for script in ./*.sh ./*.command Dev/*.sh Tests/*.sh; do bash -n "$script"; done
# Batch the library sources. Installer and package manifest have top-level code.
swiftc -frontend -parse -swift-version 6 Sources/*.swift Tests/*.swift
swiftc -frontend -parse -swift-version 6 -D LIVE -D TANDEM_RUST Sources/*.swift Dev/{Factory,LiveSources,Live}.swift
for script in Package.swift Dev/Install.swift Dev/Version.swift; do swiftc -frontend -parse -swift-version 6 "$script"; done
echo "PASS shell and Swift syntax"
python3 -B Tests/ci_plan_test.py

tmp=$(mktemp -d)
trap 'wait || true; rm -rf "$tmp"' EXIT
# Compile the locked Rust dependencies in parallel with the Foundation tests.
# The debug static library and unit tests share Cargo's cached dependencies.
target=${CARGO_TARGET_DIR:-"$PWD/RustCore/target"}
(
  export CARGO_PROFILE_DEV_DEBUG=0 CARGO_PROFILE_TEST_DEBUG=0
  args=(--locked --manifest-path RustCore/Cargo.toml --target-dir "$target" --lib)
  cargo test "${args[@]}"
  cargo build "${args[@]}"
) &
rust_job=$!

# One frontend invocation per test executable, without release optimization.
flags=(-swift-version 6 -Onone -whole-module-optimization)
swiftc "${flags[@]}" -D WORKSPACE_TEST Sources/{Features,Model,Streaming}.swift Tests/{WorkspaceFileTest,ReadingStoreChecks}.swift -o "$tmp/workspace"
"$tmp/workspace"
swiftc "${flags[@]}" -D DRAFT_TEST -D WORKSPACE_TEST Sources/{Composer,Features,Streaming}.swift Tests/DraftTest.swift -o "$tmp/draft"
"$tmp/draft"
bash Tests/usage.sh --logs
bash Tests/project-reader.sh
# Separate executables and temporary homes. The send suite replaces the
# process-backed RPC, while history still compiles the real transport.
send_job=
if [[ $(uname -s) == Linux ]]; then
  bash Tests/send-path.sh &
  send_job=$!
fi
TANDEM_RUST=0 bash Tests/history.sh --offline
if [[ -n $send_job ]]; then wait "$send_job"; fi

# The 0.15 branch predates both modules. If any part of the new suite is
# present, require all of it so deleting one source/test cannot hide a failure.
if [[ -f Sources/HistorySearch.swift || -f Sources/Formula.swift || -f Tests/HistorySearchTest.swift ]]; then
  swiftc "${flags[@]}" Sources/HistorySearch.swift Tests/HistorySearchTest.swift -o "$tmp/history"
  "$tmp/history"

  # The full Markdown fixture needs AppKit. Exercise the parser directly here.
  cat > "$tmp/main.swift" <<'SWIFT'
import Foundation

let line = #"价格 $5 到 $10，`$x$` 和 $\frac{\alpha_i}{\sqrt{x^2}}$"#
let spans = Formula.spans(line)
precondition(spans.count == 1 && spans[0].closed && Formula.parse(spans[0].body) != nil)
let mixed = #"价格$5，公式$x^2$一共有两项。Price $3.50 and \(y\)."#
precondition(Formula.spans(mixed).map(\.body) == ["x^2", "y"])
precondition(Formula.spans("` 文字 ``$code$``，$x$").map(\.body) == ["x"])
precondition(ReplyMarkdown.cells("|$5.50|$x^2$|$2|x|$|") == ["$5.50", "$x^2$", "$2|x|$"])
precondition(Formula.spans(#"\(x^"#).first?.closed == false)
precondition(Formula.parse(#"\unknown{a}"#) == nil)
precondition(Formula.parse(String(repeating: "{", count: 100)) == nil)
let block = ["$$", "x = 1 +", "", "2", "$$"]
precondition(Formula.block(block, at: 0)?.next == block.count)
let prefix = String(repeating: "a", count: 500) + "\n1\n2\n3\n"
let equation = block.joined(separator: "\n")
var slices = ReplySlices()
_ = slices.render(prefix + "$$\nx = 1 +\n\n2")
precondition(slices.render(prefix + equation + "\n\nend") == [prefix + equation + "\n\n", "end"])

let find = TranscriptLocator("abc", snippet: "…第二次 abc")
precondition(find.match("第一次 abc")?.preferred == false)
let match = find.match("第二次\n ABC")
precondition(match?.preferred == true && match?.range == NSRange(location: 5, length: 3))
print("PASS formulas, streaming display blocks and contextual search")
SWIFT
  swiftc "${flags[@]}" Sources/{Formula,Streaming,TimelinePolicy,ReplyMarkdown}.swift "$tmp/main.swift" -o "$tmp/parser"
  "$tmp/parser"
else
  echo "SKIP history search and formula tests (pre-0.16 sources)"
fi

# The Swift compiler only needs the C header. Wait for Cargo at link time.
swiftc "${flags[@]}" -c -D TANDEM_RUST -I RustCore/include \
  Sources/{Streaming,TimelinePolicy,CodexWire}.swift Tests/StreamingCoreTest.swift \
  -o "$tmp/core.o"
wait "$rust_job"
swiftc "$tmp/core.o" "$target/debug/libtandem_wire.a" -o "$tmp/core"
"$tmp/core"

# The same transport as the app, with local pipes and an offline test peer.
swiftc "${flags[@]}" -D TANDEM_RUST -I RustCore/include \
  Sources/{Bridge,RPC,CodexWire,Streaming}.swift Tests/PipeTest.swift \
  "$target/debug/libtandem_wire.a" -o "$tmp/pipe"
"$tmp/pipe"
