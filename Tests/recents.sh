#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d)
echo "Test artifacts: $d"
export CODEX_HOME="$d/fixture"
mkdir -p "$CODEX_HOME"
source Dev/rust.sh
swiftc -O -whole-module-optimization -swift-version 6 \
  ${WIRE_FLAGS[@]+"${WIRE_FLAGS[@]}"} \
  Sources/{Features,Chat,Bridge,RPC,CodexWire,Attachment,Composer,Desk,Model,Panels,ReplyMarkdown,Formula,Transcript,Workspace,Sessions,HistorySearch,Selection,ActivityRows,TimelinePolicy,Timeline,Usage,Runtime,Streaming,Activity}.swift \
  Tests/RecentBench.swift ${WIRE_LINK[@]+"${WIRE_LINK[@]}"} -o "$d/test"
/usr/bin/time -l "$d/test" "$d" "$@" || {
  status=$?
  if [[ ${GITHUB_ACTIONS:-} == true ]]; then
    mkdir -p build/recents
    cp "$d/"*.png build/recents/ || true
  fi
  exit "$status"
}
