#!/bin/bash
# bash Tests/soak.sh [8h] | tee soak.log
set -euo pipefail
cd "$(dirname "$0")/.."
source Dev/sources.sh
if [[ $(uname -s) != Darwin || $# -gt 1 || ( $# == 1 && ${1:-} != 8h ) ]]; then
  echo "Usage on macOS: bash Tests/soak.sh [8h]" >&2
  exit 2
fi
d=$(mktemp -d "${TMPDIR:-/tmp}/tandem-soak.XXXXXXXX")
child=
cleanup() {
  if [[ -n $child ]]; then kill "$child" 2>/dev/null || true; fi
  rm -rf "$d"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
mkdir -p "$d"/{home,codex,xdg,tmp}
export HOME="$d/home" CFFIXED_USER_HOME="$d/home" CODEX_HOME="$d/codex" XDG_CONFIG_HOME="$d/xdg" TMPDIR="$d/tmp"
swiftc -swift-version 6 -O -whole-module-optimization -module-cache-path "$d/cache" \
  "${CORE_SOURCES[@]}" Sources/DisplaySampling.swift \
  Tests/SoakTest.swift -o "$d/test"
env -i HOME="$HOME" CFFIXED_USER_HOME="$HOME" CODEX_HOME="$CODEX_HOME" \
  XDG_CONFIG_HOME="$XDG_CONFIG_HOME" TMPDIR="$TMPDIR" "$d/test" "$@" &
child=$!
wait "$child"
child=
