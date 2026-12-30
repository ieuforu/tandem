#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Dev/sources.sh
d=$(mktemp -d)
echo "Test artifacts: $d"
export CODEX_HOME="$d/fixture"
mkdir -p "$CODEX_HOME" "$d/home" "$d/xdg"
swiftc -swift-version 6 "${VIEW_SOURCES[@]}" "${CORE_SOURCES[@]}" Tests/{ActivityTest,ActivityFilterChecks}.swift -o "$d/test"
if [[ "${1:-}" == --notifications ]]; then
  mkdir -p "$d/home/.local/bin"
  ln -s "$d/test" "$d/home/.local/bin/codex"
fi
HOME="$d/home" CFFIXED_USER_HOME="$d/home" XDG_CONFIG_HOME="$d/xdg" "$d/test" "$d" "$@"
