#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Dev/sources.sh
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
mkdir -p "$d/home" "$d/p" "$d/q"
swiftc -swift-version 6 -whole-module-optimization \
  "${VIEW_SOURCES[@]}" "${CORE_SOURCES[@]}" \
  Tests/ProjectMode.swift -o "$d/test"
export CODEX_HOME="$d/home" CFFIXED_USER_HOME="$d/home"
prefs="tandem.project-mode.$(uuidgen)"
for action in set read; do
  "$d/test" "$prefs" "$d/p" "$d/q" "$action"
done
