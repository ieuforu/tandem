#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Dev/sources.sh
d=$(mktemp -d)
export CODEX_HOME="$d/fixture"
mkdir -p "$CODEX_HOME"
swiftc -swift-version 6 -O -whole-module-optimization "${CORE_SOURCES[@]}" Tests/EdgeBench.swift -o "$d/test"
"$d/test"
