#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d)
echo "Test artifacts: $d"
export CODEX_HOME="$d/fixture"
mkdir -p "$CODEX_HOME" "$d/home/.local/bin" "$d/xdg"
source Dev/rust.sh
swiftc -O -whole-module-optimization -swift-version 6 \
  ${WIRE_FLAGS[@]+"${WIRE_FLAGS[@]}"} \
  Sources/{Features,Chat,Bridge,RPC,CodexWire,Attachment,Composer,Desk,Model,Panels,ReplyMarkdown,Formula,Transcript,Workspace,Sessions,HistorySearch,Selection,ActivityRows,TimelinePolicy,Timeline,Usage,Runtime,Streaming,Activity}.swift \
  Tests/RecentBench.swift ${WIRE_LINK[@]+"${WIRE_LINK[@]}"} -o "$d/test"
# Keep the CLI lookup used by RPC.connect when isolating the test's
# preferences. The npm launcher may need a local node executable too.
for tool in codex node; do
  if [[ -x $HOME/.local/bin/$tool ]]; then
    ln -s "$HOME/.local/bin/$tool" "$d/home/.local/bin/$tool"
  fi
done
HOME="$d/home" CFFIXED_USER_HOME="$d/home" XDG_CONFIG_HOME="$d/xdg" \
  /usr/bin/time -l "$d/test" "$d" "$@" || {
  status=$?
  if [[ ${GITHUB_ACTIONS:-} == true ]]; then
    mkdir -p build/recents
    cp "$d/"*.png build/recents/ || true
  fi
  exit "$status"
}
