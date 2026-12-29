#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d)
echo "Test artifacts: $d"
export CODEX_HOME="$d/fixture"
mkdir -p "$CODEX_HOME"
source Dev/rust.sh
swiftc -O -whole-module-optimization -swift-version 6 -D SCROLL_TEST \
  ${WIRE_FLAGS[@]+"${WIRE_FLAGS[@]}"} \
  Sources/{Features,Chat,Bridge,RPC,CodexWire,Attachment,Composer,Glass,ContextCompaction,Desk,Model,Panels,ReplyMarkdown,Formula,Transcript,Workspace,Sessions,HistorySearch,Selection,Typography,ActivityRows,TimelinePolicy,Timeline,Usage,Runtime,Streaming,Activity}.swift \
  Tests/{FenceTest,ScrollProbe}.swift ${WIRE_LINK[@]+"${WIRE_LINK[@]}"} -o "$d/test"
"$d/test" "$d" 5 --split
for rows in 40 400 1200 3600; do
  "$d/test" "$d" "$rows"
done
# Exercise the two-to-three digit width change while following the end.
"$d/test" "$d" 40 -Tandem.showCodeNumbers YES
"$d/test" "$d" 1200 --reading --crlf --split -Tandem.showCodeNumbers NO
"$d/test" "$d" 1200 --reading --crlf --split -Tandem.showCodeNumbers YES
"$d/test" "$d" 400 --reading --wide
"$d/test" "$d" 1600 --paragraph
