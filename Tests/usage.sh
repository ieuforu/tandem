#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Dev/sources.sh
d=$(mktemp -d)
if [[ ${1:-} == --logs || $(uname -s) != Darwin ]]; then
  trap 'rm -rf "$d"' EXIT
  swiftc -swift-version 6 -whole-module-optimization -D USAGE_LOG_TEST \
    Sources/{Features,Streaming,Usage,Bridge,RPC}.swift Tests/UsageTest.swift -o "$d/test"
  CODEX_HOME="$d" "$d/test" "$d"
  exit 0
fi
flags=(-swift-version 6)
if [[ ${1:-} == --headless ]]; then
  flags+=(-D USAGE_HEADLESS_TEST -whole-module-optimization)
  trap 'rm -rf "$d"' EXIT
else
  echo "Test artifacts: $d"
fi
swiftc "${flags[@]}" "${VIEW_SOURCES[@]}" "${CORE_SOURCES[@]}" Tests/UsageTest.swift -o "$d/test"
mkdir -p "$d/home"
HOME="$d/home" CFFIXED_USER_HOME="$d/home" CODEX_HOME="$d" "$d/test" "$d"
