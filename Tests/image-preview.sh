#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Dev/sources.sh
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
mkdir -p "$d/home" "$d/xdg" "$d/fixture" "$d/shots"
swiftc -swift-version 6 -whole-module-optimization \
  "${VIEW_SOURCES[@]}" "${CORE_SOURCES[@]}" Sources/CodexWire.swift \
  Tests/ImagePreviewTest.swift -o "$d/test"
HOME="$d/home" CFFIXED_USER_HOME="$d/home" CODEX_HOME="$d/fixture" XDG_CONFIG_HOME="$d/xdg" \
  "$d/test" "$d/shots"
