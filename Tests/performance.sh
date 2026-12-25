#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d)
echo "Test artifacts: $d"
export CODEX_HOME="$d/fixture"
swiftc -swift-version 6 Sources/{Model,Chat,RPC,Features,Bridge,Attachment,Usage,Runtime,Streaming,Activity}.swift Tests/HistoryTest.swift -o "$d/history"
"$d/history"
swiftc -swift-version 6 Sources/{Features,Chat,Bridge,RPC,Attachment,Composer,Desk,Model,Panels,ReplyMarkdown,Transcript,Workspace,Sessions,Selection,ActivityRows,TimelinePolicy,Timeline,Usage,Runtime,Streaming,Activity}.swift Tests/TimelineTest.swift -o "$d/timeline"
"$d/timeline" "$d"
