#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d)
echo "Test artifacts: $d"
export CODEX_HOME="$d/fixture"
mkdir -p "$CODEX_HOME"
swiftc -whole-module-optimization -swift-version 6 Sources/{Features,Chat,Bridge,RPC,Attachment,Composer,Desk,Model,Panels,ReplyMarkdown,Transcript,Workspace,Sessions,Selection,ActivityRows,TimelinePolicy,Timeline,Usage,Runtime,Streaming,Activity}.swift Tests/RecentBench.swift -o "$d/test"
/usr/bin/time -l "$d/test" "$d" "$@"
