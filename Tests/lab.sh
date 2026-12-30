#!/bin/bash
# Performance fixture only. No visible windows, login, network or production Codex process.
set -euo pipefail
cd "$(dirname "$0")/.."
mode=${1:-"--lab"}
if (( $# > 1 )) || [[ "$mode" != --lab && "$mode" != --timeline && "$mode" != --genui && "$mode" != --blocks && "$mode" != --baseline ]]; then
  echo "Usage: bash Tests/lab.sh [--timeline | --genui | --blocks | --baseline]" >&2
  exit 2
fi
source Dev/sources.sh
d=$(mktemp -d "${TMPDIR:-/tmp}/tandem-lab.XXXXXXXX")
trap 'rm -rf "$d"' EXIT
mkdir -p "$d"/{home,xdg,codex,tmp}
swiftc -swift-version 6 -O -whole-module-optimization -num-threads 4 -D SCROLL_TEST \
  "${VIEW_SOURCES[@]}" "${CORE_SOURCES[@]}" Sources/{CodexWire,DisplaySampling}.swift \
  Tests/{ScrollProbe,RenderLab,HistoryStress,GenUILab}.swift -o "$d/replay"
cd "$d"
env -i PATH=/usr/bin:/bin HOME="$d/home" CFFIXED_USER_HOME="$d/home" \
  CODEX_HOME="$d/codex" XDG_CONFIG_HOME="$d/xdg" TMPDIR="$d/tmp" "$d/replay" "$d" "$mode"
