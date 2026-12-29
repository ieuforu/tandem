#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Dev/sources.sh
d=$(mktemp -d)
echo "Test artifacts: $d"
export CODEX_HOME="$d/fixture"
swiftc -O -DSTREAM_TEST -whole-module-optimization -swift-version 6 \
  "${VIEW_SOURCES[@]}" "${CORE_SOURCES[@]}" Sources/CodexWire.swift \
  Tests/PrependTest.swift -o "$d/test"
"$d/test" "$d"
