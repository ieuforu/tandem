#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d "${TMPDIR:-/tmp}/tandem-send.XXXXXXXX")
echo "Test artifacts: $d"
export CODEX_HOME="$d/fixture"
mkdir -p "$CODEX_HOME"
# Retain wire data types and JSON accessors. Never compile the process-backed RPC.
sed '/^@MainActor final class RPC/,$d' Sources/RPC.swift > "$d/Wire.swift"
if [[ $(uname -s) == Linux ]]; then
  swiftc -whole-module-optimization -swift-version 6 \
    Sources/{Features,Chat,Bridge,Attachment,Runtime,Streaming,Activity}.swift \
    "$d/Wire.swift" Tests/{HistoryHeadless,SendPathTest}.swift -o "$d/test"
  mkdir -p "$d/home" "$d/xdg"
  HOME="$d/home" XDG_CONFIG_HOME="$d/xdg" "$d/test" "$d"
  rm -rf "$d"
  exit 0
fi
swiftc -DSTREAM_TEST -whole-module-optimization -swift-version 6 \
  Sources/{Features,Chat,Bridge,Attachment,Composer,Glass,ContextCompaction,Desk,Model,Panels,ReplyMarkdown,Formula,Transcript,Workspace,Sessions,HistorySearch,Selection,Typography,ActivityRows,TimelinePolicy,Timeline,Usage,Runtime,Streaming,Activity}.swift \
  "$d/Wire.swift" Tests/SendPathTest.swift -o "$d/test"
mkdir -p "$d/home"
cp Assets/OpenAI-Blossom.svg "$d/"
HOME="$d/home" CFFIXED_USER_HOME="$d/home" "$d/test" "$d" "$@"
