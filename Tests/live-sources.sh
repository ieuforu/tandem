#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
swiftc -swift-version 6 Dev/LiveSources.swift Tests/LiveSourcesTest.swift -o "$d/watch"
"$d/watch"
