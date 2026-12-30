#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Dev/sources.sh
d=$(mktemp -d)
export CODEX_HOME="$d/fixture"
mkdir -p "$CODEX_HOME"
swiftc -swift-version 6 "${CORE_SOURCES[@]}" Tests/FrameClockTest.swift -o "$d/test"
"$d/test" "$@"
