#!/bin/bash
# CLI recovery and native timeline correctness. --paginated exercises Codex 0.180 cold indexes.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -gt 1 || ( $# == 1 && ${1:-} != --cli && ${1:-} != --paginated && ${1:-} != --offline ) ]]; then
  echo "Usage: bash Tests/history.sh [--cli|--paginated|--offline]" >&2
  exit 2
fi
native=1
if [[ $(uname -s) == Linux ]]; then
  native=0
  if [[ ${TANDEM_CI_SUITE:-} == performance && ${1:-} != --offline ]]; then
    echo "需要在 Mac 上运行原生时间线性能测试。" >&2
    exit 2
  fi
  export TANDEM_RUST="${TANDEM_RUST:-0}"
fi
d=$(mktemp -d)
echo "Test artifacts: $d"
export CODEX_HOME="$d/fixture"
mkdir -p "$CODEX_HOME"
source Dev/rust.sh
# The release profile only measures the synthetic timeline, without a CLI.
if [[ ${TANDEM_CI_SUITE:-} != performance || $# == 1 ]]; then
  core=(Sources/{Chat,RPC,CodexWire,Features,Bridge,Attachment,Runtime,Streaming,Activity}.swift)
  if (( native )); then core+=(Sources/{Model,Usage}.swift)
  else core+=(Tests/HistoryHeadless.swift); fi
  if [[ ${1:-} == --offline ]]; then
    core+=(-D HISTORY_OFFLINE -D PROJECT_READER_TEST Sources/{ActivityRows,Workspace,Sessions,HistorySearch}.swift
      Tests/{ActivityFilterChecks,RecentCacheChecks}.swift)
  fi
  swiftc -swift-version 6 -whole-module-optimization ${WIRE_FLAGS[@]+"${WIRE_FLAGS[@]}"} \
    "${core[@]}" Tests/HistoryTest.swift ${WIRE_LINK[@]+"${WIRE_LINK[@]}"} -o "$d/history"
  if [[ ${1:-} == --offline ]]; then
    mkdir -p "$d/home" "$d/xdg"
    HOME="$d/home" CFFIXED_USER_HOME="$d/home" XDG_CONFIG_HOME="$d/xdg" "$d/history" "$d"
    rm -rf "$d"
    exit 0
  fi
  # Route the real RPC executable lookup through a temporary home. npm's
  # Codex launcher also needs node when the user installed it via nvm.
  bin="$d/home/.local/bin"
  mkdir -p "$bin" "$d/xdg"
  for tool in codex node; do
    exe="$HOME/.local/bin/$tool"
    if [[ ! -x $exe ]]; then exe=$(command -v "$tool" || true); fi
    if [[ $exe == /* && -x $exe ]]; then ln -s "$exe" "$bin/$tool"; fi
  done
  [[ -x $bin/codex ]] || { echo "未找到 Codex CLI。请先安装 codex。" >&2; exit 2; }
  if [[ ${1:-} == --paginated ]]; then export TANDEM_TEST_PAGINATED=1; fi
  HOME="$d/home" CFFIXED_USER_HOME="$d/home" XDG_CONFIG_HOME="$d/xdg" \
    HTTP_PROXY=http://127.0.0.1:1 HTTPS_PROXY=http://127.0.0.1:1 NO_PROXY=localhost,127.0.0.1,::1 \
    "$d/history" "$d"
fi
if [[ $native == 0 || ${1:-} == --cli || ${1:-} == --paginated ]]; then exit 0; fi
swiftc -swift-version 6 ${WIRE_FLAGS[@]+"${WIRE_FLAGS[@]}"} Sources/{Features,Chat,Bridge,RPC,CodexWire,Attachment,Composer,Glass,ContextCompaction,Desk,Model,Panels,ReplyMarkdown,Formula,Transcript,Workspace,Sessions,HistorySearch,Selection,Typography,ActivityRows,TimelinePolicy,Timeline,Usage,Runtime,Streaming,Activity}.swift Tests/TimelineTest.swift ${WIRE_LINK[@]+"${WIRE_LINK[@]}"} -o "$d/timeline"
mkdir -p "$d/home" "$d/xdg"
HOME="$d/home" CFFIXED_USER_HOME="$d/home" XDG_CONFIG_HOME="$d/xdg" "$d/timeline" "$d"
