#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Dev/sources.sh
d=$(mktemp -d)
echo "Test artifacts: $d"
export CODEX_HOME="$d/fixture"
mkdir -p "$CODEX_HOME" "$d/home" "$d/xdg"
source Dev/rust.sh
swiftc -O -whole-module-optimization -swift-version 6 -D SCROLL_TEST \
  ${WIRE_FLAGS[@]+"${WIRE_FLAGS[@]}"} \
  "${VIEW_SOURCES[@]}" "${CORE_SOURCES[@]}" Sources/CodexWire.swift \
  Tests/{ScrollTest,ScrollProbe,ReadingStoreChecks}.swift ${WIRE_LINK[@]+"${WIRE_LINK[@]}"} -o "$d/test"
# Keep the sidebar and reading preference changes local to this run.
export HOME="$d/home" CFFIXED_USER_HOME="$d/home" XDG_CONFIG_HOME="$d/xdg"
if [[ ${1:-} == --headless ]]; then
  "$d/test" "$d" --headless | tee "$d/headless.log"
  grep -Fxq "PASS headless scroll replay complete" "$d/headless.log"
  exit 0
fi
if [[ ${1:-} == --resources ]]; then
  exec "$d/test" "$d" "$1"
fi
if [[ ${TANDEM_CI_SUITE:-} == functional ]]; then
  exec "$d/test" "$d"
fi
/usr/bin/time -l "$d/test" "$d"
/usr/bin/time -l "$d/test" "$d" --short
/usr/bin/time -l "$d/test" "$d" --deep
