#!/bin/bash
# Performance fixture only. No visible windows, login, network or production Codex process.
set -euo pipefail
cd "$(dirname "$0")/.."
source Dev/sources.sh
d=$(mktemp -d "${TMPDIR:-/tmp}/tandem-history-stress.XXXXXXXX")
trap 'rm -rf "$d"' EXIT
mkdir -p "$d"/{home,xdg,codex,tmp}
swiftc -swift-version 6 -O -whole-module-optimization -D SCROLL_TEST \
  "${VIEW_SOURCES[@]}" "${CORE_SOURCES[@]}" Sources/{CodexWire,DisplaySampling}.swift \
  Tests/{ScrollProbe,HistoryStress}.swift -o "$d/replay"
cd "$d"
env -i PATH=/usr/bin:/bin HOME="$d/home" CFFIXED_USER_HOME="$d/home" \
  CODEX_HOME="$d/codex" XDG_CONFIG_HOME="$d/xdg" TMPDIR="$d/tmp" "$d/replay" "$d"
