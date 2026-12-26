#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d)
echo "Test artifacts: $d"
swiftc -swift-version 6 Sources/{Features,Chat,Bridge,RPC,Attachment,Composer,Desk,Model,Panels,ReplyMarkdown,Formula,Transcript,Workspace,Sessions,HistorySearch,Selection,ActivityRows,TimelinePolicy,Timeline,Usage,Runtime,Streaming,Activity}.swift Tests/UsageTest.swift -o "$d/test"
CODEX_HOME="$d" "$d/test" "$d"
