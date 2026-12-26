#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
source Dev/rust.sh
flags=(-swift-version 6 -O -whole-module-optimization)
if [[ ${1:-} != --bench-only ]]; then
  swiftc "${flags[@]}" ${WIRE_FLAGS[@]+"${WIRE_FLAGS[@]}"} \
    Sources/{Streaming,TimelinePolicy,CodexWire}.swift Tests/StreamingCoreTest.swift \
    ${WIRE_LINK[@]+"${WIRE_LINK[@]}"} -o "$d/test"
  "$d/test"
fi
if [[ ${1:-} == --bench || ${1:-} == --bench-only ]]; then
  swiftc "${flags[@]}" Sources/{Streaming,TimelinePolicy}.swift Tests/StreamingCoreBench.swift -o "$d/bench"
  "$d/bench"
fi
