#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Dev/sources.sh
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
export CODEX_HOME="$d/fixture"
mkdir -p "$CODEX_HOME"
export TANDEM_RUST=1
probe=0
if [[ $# == 1 && ( $1 == --storage || $1 == --coalesced || $1 == --aggregate ) ]]; then
  export CARGO_NET_OFFLINE=true
  probe=1
fi
source Dev/rust.sh
if [[ ${TANDEM_CI_SUITE:-} != performance && $probe == 0 ]]; then
  cargo test --manifest-path RustCore/Cargo.toml --locked --release
  bash Tests/pipe.sh
fi
core=("${CORE_SOURCES[@]}" Sources/CodexWire.swift)
swiftc -swift-version 6 -O -whole-module-optimization "${WIRE_FLAGS[@]}" "${core[@]}" \
  Tests/WireIntegrationTest.swift "${WIRE_LINK[@]}" -o "$d/wire"
"$d/wire" "$@"
