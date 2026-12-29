#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Dev/sources.sh
d=$(mktemp -d)
echo "Test artifacts: $d"
export CODEX_HOME="$d/fixture"
if [[ ${1:-} == --headless ]]; then
  trap 'rm -rf "$d"' EXIT
fi
swiftc -DMARKDOWN_TEST -whole-module-optimization -swift-version 6 "${VIEW_SOURCES[@]}" "${CORE_SOURCES[@]}" Tests/MarkdownTest.swift -o "$d/test"
mkdir -p "$d/home" "$CODEX_HOME"
HOME="$d/home" CFFIXED_USER_HOME="$d/home" "$d/test" "$d" "$@"
