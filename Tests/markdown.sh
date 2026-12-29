#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d)
echo "Test artifacts: $d"
export CODEX_HOME="$d/fixture"
if [[ ${1:-} == --headless ]]; then
  trap 'rm -rf "$d"' EXIT
fi
swiftc -DMARKDOWN_TEST -whole-module-optimization -swift-version 6 Sources/{Features,Chat,Bridge,RPC,Attachment,Composer,Glass,ContextCompaction,Desk,Model,Panels,ReplyMarkdown,Formula,Transcript,Workspace,Sessions,HistorySearch,Selection,Typography,ActivityRows,TimelinePolicy,Timeline,Usage,Runtime,Streaming,Activity}.swift Tests/MarkdownTest.swift -o "$d/test"
mkdir -p "$d/home" "$CODEX_HOME"
HOME="$d/home" CFFIXED_USER_HOME="$d/home" "$d/test" "$d" "$@"
