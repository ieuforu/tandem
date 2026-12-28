#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
mkdir -p "$d/home" "$d/xdg"
swiftc -swift-version 6 -whole-module-optimization -D PROJECT_READER_TEST \
  Sources/{Workspace,Bridge,Streaming}.swift Tests/{ProjectReaderTest,GitChangeFilterChecks,DiffTextChecks,PictureReadChecks}.swift \
  -o "$d/test"
HOME="$d/home" CFFIXED_USER_HOME="$d/home" XDG_CONFIG_HOME="$d/xdg" "$d/test" "$d"
