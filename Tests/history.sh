#!/bin/bash
# CLI recovery and native timeline correctness. CI selects the short fixtures.
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d)
echo "Test artifacts: $d"
export CODEX_HOME="$d/fixture"
source Dev/rust.sh
# The release profile only measures the synthetic timeline, without a CLI.
if [[ ${TANDEM_CI_SUITE:-} != performance ]]; then
  swiftc -swift-version 6 ${WIRE_FLAGS[@]+"${WIRE_FLAGS[@]}"} Sources/{Model,Chat,RPC,CodexWire,Features,Bridge,Attachment,Usage,Runtime,Streaming,Activity}.swift Tests/HistoryTest.swift ${WIRE_LINK[@]+"${WIRE_LINK[@]}"} -o "$d/history"
  "$d/history"
fi
swiftc -swift-version 6 ${WIRE_FLAGS[@]+"${WIRE_FLAGS[@]}"} Sources/{Features,Chat,Bridge,RPC,CodexWire,Attachment,Composer,Desk,Model,Panels,ReplyMarkdown,Formula,Transcript,Workspace,Sessions,HistorySearch,Selection,ActivityRows,TimelinePolicy,Timeline,Usage,Runtime,Streaming,Activity}.swift Tests/TimelineTest.swift ${WIRE_LINK[@]+"${WIRE_LINK[@]}"} -o "$d/timeline"
"$d/timeline" "$d"
