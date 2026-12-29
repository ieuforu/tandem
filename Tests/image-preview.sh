#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
mkdir -p "$d/home" "$d/xdg" "$d/fixture" "$d/shots"
swiftc -swift-version 6 -whole-module-optimization \
  Sources/{Features,Chat,Bridge,RPC,CodexWire,Attachment,Composer,Glass,ContextCompaction,Desk,Model,Panels,ReplyMarkdown,Formula,Transcript,Workspace,Sessions,HistorySearch,Selection,Typography,ActivityRows,TimelinePolicy,Timeline,Usage,Runtime,Streaming,Activity}.swift \
  Tests/ImagePreviewTest.swift -o "$d/test"
HOME="$d/home" CFFIXED_USER_HOME="$d/home" CODEX_HOME="$d/fixture" XDG_CONFIG_HOME="$d/xdg" \
  "$d/test" "$d/shots"
