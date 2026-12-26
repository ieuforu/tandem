#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
export CODEX_HOME="$d/fixture"
mkdir -p "$CODEX_HOME"
export TANDEM_RUST=1
source Dev/rust.sh
if [[ ${TANDEM_CI_SUITE:-} != performance ]]; then
  cargo test --manifest-path RustCore/Cargo.toml --locked --release
fi
core=(Sources/{Model,Features,Chat,Attachment,Bridge,RPC,CodexWire,Usage,Runtime,Streaming,Activity}.swift)
swiftc -swift-version 6 -O -whole-module-optimization "${WIRE_FLAGS[@]}" "${core[@]}" \
  Tests/WireIntegrationTest.swift "${WIRE_LINK[@]}" -o "$d/wire"
"$d/wire"
