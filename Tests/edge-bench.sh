#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d)
export CODEX_HOME="$d/fixture"
mkdir -p "$CODEX_HOME"
swiftc -swift-version 6 -O -whole-module-optimization Sources/{Model,Features,Chat,Attachment,Bridge,RPC,Usage,Runtime,Streaming,Activity}.swift Tests/EdgeBench.swift -o "$d/test"
"$d/test"
