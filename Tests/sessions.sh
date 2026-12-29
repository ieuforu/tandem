#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
source Dev/sources.sh
d=$(mktemp -d)
echo "Test artifacts: $d"
swiftc -swift-version 6 "${VIEW_SOURCES[@]}" "${CORE_SOURCES[@]}" Tests/SessionTests.swift -o "$d/test"
"$d/test" "$d" "$@"
