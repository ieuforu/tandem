#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -gt 1 || ( $# == 1 && ${1:-} != --search ) ]]; then
  echo "Usage: bash Tests/recents.sh [--search]" >&2
  exit 2
fi
if [[ $(uname -s) == Linux ]]; then
  if [[ ${1:-} != --search ]]; then
    echo "Linux 仅支持 bash Tests/recents.sh --search。原生窗口测试需要 Mac。" >&2
    exit 2
  fi
  export TANDEM_RUST="${TANDEM_RUST:-0}"
  sources=(-D HISTORY_OFFLINE -D PROJECT_READER_TEST
    Sources/{Features,Chat,Bridge,RPC,CodexWire,Attachment,Workspace,Sessions,HistorySearch,ActivityRows,Runtime,Streaming,Activity}.swift
    Tests/HistoryHeadless.swift)
else
  sources=(-O
    Sources/{Features,Chat,Bridge,RPC,CodexWire,Attachment,Composer,Glass,ContextCompaction,Desk,Model,Panels,ReplyMarkdown,Formula,Transcript,Workspace,Sessions,HistorySearch,Selection,Typography,ActivityRows,TimelinePolicy,Timeline,Usage,Runtime,Streaming,Activity}.swift)
fi

d=$(mktemp -d)
echo "Test artifacts: $d"
export CODEX_HOME="$d/fixture"
mkdir -p "$CODEX_HOME" "$d/home/.local/bin" "$d/xdg"
# Keep the CLI lookup used by RPC.connect when isolating the test's
# preferences. The npm launcher may need a local node executable too.
for tool in codex node; do
  exe="$HOME/.local/bin/$tool"
  if [[ ! -x $exe && ${1:-} == --search ]]; then exe=$(command -v "$tool" || true); fi
  if [[ $exe == /* && -x $exe ]]; then ln -s "$exe" "$d/home/.local/bin/$tool"; fi
done
if [[ ${1:-} == --search && ! -x $d/home/.local/bin/codex ]]; then
  echo "未找到 Codex CLI。请先安装 codex。" >&2
  exit 2
fi

source Dev/rust.sh
swiftc -whole-module-optimization -swift-version 6 \
  ${WIRE_FLAGS[@]+"${WIRE_FLAGS[@]}"} "${sources[@]}" \
  Tests/RecentBench.swift ${WIRE_LINK[@]+"${WIRE_LINK[@]}"} -o "$d/test"
export HOME="$d/home" CFFIXED_USER_HOME="$d/home" XDG_CONFIG_HOME="$d/xdg"
if [[ ${1:-} == --search ]]; then
  HTTP_PROXY=http://127.0.0.1:1 HTTPS_PROXY=http://127.0.0.1:1 NO_PROXY=localhost,127.0.0.1,::1 \
    "$d/test" "$d" --search
  exit 0
fi
/usr/bin/time -l "$d/test" "$d" "$@" || {
  status=$?
  if [[ ${GITHUB_ACTIONS:-} == true ]]; then
    mkdir -p build/recents
    cp "$d/"*.png build/recents/ || true
  fi
  exit "$status"
}
