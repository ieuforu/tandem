#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d)
echo "Test artifacts: $d"
export CODEX_HOME="$d/fixture"
swiftc -O -DSTREAM_TEST -whole-module-optimization -swift-version 6 \
  Sources/{Features,Chat,Bridge,RPC,CodexWire,Attachment,Composer,Glass,ContextCompaction,Desk,Model,Panels,ReplyMarkdown,Formula,Transcript,Workspace,Sessions,HistorySearch,Selection,Typography,ActivityRows,TimelinePolicy,Timeline,Usage,Runtime,Streaming,Activity}.swift \
  Tests/PrependTest.swift -o "$d/test"
"$d/test" "$d"
