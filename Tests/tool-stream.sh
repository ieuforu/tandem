#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Dev/sources.sh
d=$(mktemp -d)
echo "Test artifacts: $d"
mkdir -p "$d"/{home,fixture,xdg}
export CODEX_HOME="$d/fixture"
swiftc -DSTREAM_TEST -whole-module-optimization -swift-version 6 "${VIEW_SOURCES[@]}" "${CORE_SOURCES[@]}" Tests/ToolStreamTest.swift -o "$d/test"
HOME="$d/home" CFFIXED_USER_HOME="$d/home" XDG_CONFIG_HOME="$d/xdg" "$d/test" "$d" "$@"
