#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Dev/sources.sh
d=$(mktemp -d)
echo "Test artifacts: $d"
export CODEX_HOME="$d/fixture"
mkdir -p "$CODEX_HOME" "$d/home" "$d/xdg"
swiftc -DSTREAM_TEST -whole-module-optimization -swift-version 6 "${VIEW_SOURCES[@]}" "${CORE_SOURCES[@]}" Tests/StreamTest.swift -o "$d/test"
HOME="$d/home" CFFIXED_USER_HOME="$d/home" XDG_CONFIG_HOME="$d/xdg" "$d/test" "$d"
