#!/bin/bash
# Isolated transport checks for macOS and Linux. No Codex CLI needed.
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
export TANDEM_RUST="${TANDEM_RUST:-0}"
source Dev/rust.sh
swiftc -swift-version 6 -whole-module-optimization \
  ${WIRE_FLAGS[@]+"${WIRE_FLAGS[@]}"} \
  Sources/{Bridge,RPC,CodexWire,Streaming}.swift Tests/PipeTest.swift \
  ${WIRE_LINK[@]+"${WIRE_LINK[@]}"} -o "$d/test"
"$d/test"
