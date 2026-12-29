#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
export TANDEM_RUST="${TANDEM_RUST:-0}"
source Dev/rust.sh
core=(Sources/{Chat,RPC,CodexWire,Features,Bridge,Attachment,Runtime,Streaming,Activity}.swift)
if [[ $(uname -s) == Linux ]]; then
  core+=(Tests/HistoryHeadless.swift)
else
  core+=(Sources/{Model,Usage,ContextCompaction}.swift)
fi
swiftc -swift-version 6 -whole-module-optimization -D SHARED_SERVER_TEST \
  ${WIRE_FLAGS[@]+"${WIRE_FLAGS[@]}"} "${core[@]}" Tests/SharedServerTest.swift \
  ${WIRE_LINK[@]+"${WIRE_LINK[@]}"} -o "$d/test"
python3 Tests/shared_server.py "${CODEX_BIN:-$(command -v codex)}" "$d/test"
