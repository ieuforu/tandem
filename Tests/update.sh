#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
bash Tests/version.sh
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
/usr/bin/zip -q -j "$d/outer.zip" build/Tandem-*-arm64.zip
swiftc -swift-version 6 -D UPDATE_TEST Sources/Updates.swift Tests/UpdateTest.swift -o "$d/check"
"$d/check" "$d" build/Tandem.app
swiftc -swift-version 6 Sources/HistorySearch.swift Tests/HistorySearchTest.swift -o "$d/search"
"$d/search"
