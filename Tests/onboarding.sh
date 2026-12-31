#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Dev/sources.sh
d=$(mktemp -d)
trap 'rm -r "$d"' EXIT
mkdir -p "$d/home" "$d/fixture"
swiftc -swift-version 6 -whole-module-optimization "${VIEW_SOURCES[@]}" "${CORE_SOURCES[@]}" Sources/CodexWire.swift Tests/OnboardingTest.swift -o "$d/test"
HOME="$d/home" CFFIXED_USER_HOME="$d/home" CODEX_HOME="$d/fixture" "$d/test" "$d"
